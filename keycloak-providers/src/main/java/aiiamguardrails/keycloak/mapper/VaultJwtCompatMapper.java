package aiiamguardrails.keycloak.mapper;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import org.keycloak.models.ClientSessionContext;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.ProtocolMapperModel;
import org.keycloak.models.UserSessionModel;
import org.keycloak.protocol.oidc.mappers.AbstractOIDCProtocolMapper;
import org.keycloak.protocol.oidc.mappers.OIDCAccessTokenMapper;
import org.keycloak.provider.ProviderConfigProperty;
import org.keycloak.representations.AccessToken;
import org.keycloak.util.JsonSerialization;

import com.fasterxml.jackson.databind.JsonNode;

/**
 * Makes Keycloak-issued access tokens usable as Vault OAuth Resource Server
 * credentials with RFC 9396 RAR ({@code authorization_details}).
 *
 * <p>Keycloak always writes a payload {@code typ} claim ({@code Bearer}) in
 * {@code TokenManager.initToken()}. Vault's OAuth RS JWT schema rejects that
 * body claim. RFC 9068 puts {@code typ} in the <em>header</em> only
 * ({@code at+jwt}), which is already handled by the client attribute
 * {@code access.token.header.type.rfc9068}. This mapper clears the payload
 * claim.
 *
 * <p>RFC 8693 {@code act} is copied from form {@code delegation_act} (JSON)
 * or synthesized from {@code delegation_actor} (a Vault-signed JWT-SVID from
 * the SPIFFE secrets engine, role {@code ai-agent}). Keycloak cannot verify a
 * Vault-issued actor token as {@code actor_token}, so the broker sends these
 * custom form fields instead. {@code act.sub}/{@code act.agent_id} carry the
 * actor token's own {@code agent_id} claim verbatim (the Vault agent registry
 * resolves the agent by it), and {@code act.spiffe_id} carries the actor
 * token's {@code sub}: the agent's SPIFFE ID.
 *
 * <p>The level of authentication survives the exchange: a token-exchange
 * request builds a fresh client session, so Keycloak's own {@code acr} mapper
 * would reset it to 1. On a token-exchange grant only (where Keycloak has
 * already verified {@code subject_token}) this mapper copies the subject
 * token's {@code acr} onto the exchanged token, plus {@code acr_time}: the
 * subject token's {@code iat}, i.e. when that level was earned, so a PEP can
 * expire a step-up long before the token itself expires.
 *
 * <p>RAR is copied into the JWT (Vault reads the claim, not the token
 * endpoint JSON body) from, in order:
 * <ol>
 *   <li>token-endpoint form parameter {@code authorization_details}</li>
 *   <li>PAR/auth-request client-session note {@code client_request_param_authorization_details}</li>
 *   <li>synthesized {@code vault:path_access} entries from {@code users.read}/{@code users.write} scopes</li>
 * </ol>
 * The synthesized write entry needs a subject token with {@code acr} &gt;= 2, so
 * Vault refuses write credentials to a token issued without a step-up.
 */
public class VaultJwtCompatMapper extends AbstractOIDCProtocolMapper implements OIDCAccessTokenMapper {

    public static final String PROVIDER_ID = "oidc-vault-jwt-compat-mapper";
    private static final String AUTH_DETAILS_CLAIM = "authorization_details";
    private static final String ACT_CLAIM = "act";
    private static final String ACR_TIME_CLAIM = "acr_time";
    private static final String DELEGATION_ACT = "delegation_act";
    private static final String DELEGATION_ACTOR = "delegation_actor";
    private static final String TOKEN_EXCHANGE_GRANT = "urn:ietf:params:oauth:grant-type:token-exchange";
    private static final String PAR_NOTE = "client_request_param_authorization_details";
    private static final String RAR_TYPE = "vault:path_access";
    private static final int STEP_UP_LOA = 2;
    private static final String READ_PATH = "database/creds/user-mcp-read-role";
    private static final String WRITE_PATH = "database/creds/user-mcp-write-role";
    private static final String TRANSFORM_PATH = "transform/encode/user-mcp-transform";
    private static final String LEASE_REVOKE_PATH = "sys/leases/revoke";

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public String getDisplayCategory() {
        return TOKEN_MAPPER_CATEGORY;
    }

    @Override
    public String getDisplayType() {
        return "Vault JWT compat (strip typ + RAR)";
    }

    @Override
    public String getHelpText() {
        return "Removes the Keycloak access-token payload typ claim and copies RFC 9396 authorization_details into the JWT so Vault OAuth Resource Server can enforce RAR.";
    }

    @Override
    public List<ProviderConfigProperty> getConfigProperties() {
        return List.of();
    }

    @Override
    public AccessToken transformAccessToken(
            AccessToken token,
            ProtocolMapperModel mappingModel,
            KeycloakSession session,
            UserSessionModel userSession,
            ClientSessionContext clientSessionCtx) {
        token.type(null);
        if ((token.getSubject() == null || token.getSubject().isBlank())
                && userSession != null
                && userSession.getUser() != null) {
            token.subject(userSession.getUser().getId());
        }

        JsonNode subject = subjectTokenPayload(session);
        String acr = subject == null ? null : text(subject, "acr");

        List<Map<String, Object>> details = firstRarFromRequest(session, clientSessionCtx);
        if (details == null) {
            details = synthesizeFromScopes(clientSessionCtx, isSteppedUp(acr));
        }
        if (details != null && !details.isEmpty()) {
            token.setOtherClaims(AUTH_DETAILS_CLAIM, details);
        }
        Map<String, Object> act = actClaim(session);
        if (act != null && !act.isEmpty()) {
            token.setOtherClaims(ACT_CLAIM, act);
        }
        if (acr != null) {
            token.setAcr(acr);
            JsonNode iat = subject.get("iat");
            if (iat != null && iat.isNumber()) {
                token.setOtherClaims(ACR_TIME_CLAIM, iat.asLong());
            }
        }
        return token;
    }

    /** The subject token's payload, only on a token-exchange grant (Keycloak has verified that token). */
    private static JsonNode subjectTokenPayload(KeycloakSession session) {
        if (!TOKEN_EXCHANGE_GRANT.equals(formParam(session, "grant_type"))) {
            return null;
        }
        String subjectToken = formParam(session, "subject_token");
        if (subjectToken == null || subjectToken.isBlank()) {
            return null;
        }
        try {
            String[] parts = subjectToken.split("\\.");
            if (parts.length < 2) {
                return null;
            }
            JsonNode payload = JsonSerialization.mapper.readTree(
                    new String(Base64.getUrlDecoder().decode(pad(parts[1])), StandardCharsets.UTF_8));
            return payload != null && payload.isObject() ? payload : null;
        } catch (Exception ignored) {
            return null;
        }
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> actClaim(KeycloakSession session) {
        String raw = formParam(session, DELEGATION_ACT);
        if (raw != null && !raw.isBlank()) {
            try {
                JsonNode node = JsonSerialization.mapper.readTree(raw);
                if (node != null && node.isObject()) {
                    return JsonSerialization.mapper.convertValue(node, Map.class);
                }
            } catch (Exception ignored) {
                // fall through to actor JWT
            }
        }
        String actorJwt = formParam(session, DELEGATION_ACTOR);
        if (actorJwt == null || actorJwt.isBlank()) {
            return null;
        }
        return actFromActorJwt(actorJwt);
    }

    private static Map<String, Object> actFromActorJwt(String jwt) {
        try {
            String[] parts = jwt.split("\\.");
            if (parts.length < 2) {
                return null;
            }
            byte[] decoded = Base64.getUrlDecoder().decode(pad(parts[1]));
            JsonNode payload = JsonSerialization.mapper.readTree(
                    new String(decoded, StandardCharsets.UTF_8));
            if (payload == null || !payload.isObject()) {
                return null;
            }
            Map<String, Object> act = new LinkedHashMap<>();
            String agentId = text(payload, "agent_id");
            String entitySub = text(payload, "sub");
            if (agentId == null || agentId.isBlank()) {
                agentId = entitySub;
            }
            if (agentId == null || agentId.isBlank()) {
                return null;
            }
            // The actor's Vault agent_id claim stays the identifier used
            // here, as it is the Vault identity/entity-alias name for
            // agent-registry resolution (see infra/local-minikube/keycloak.sh).
            // The SPIFFE ID rides alongside it.
            act.put("sub", agentId);
            act.put("agent_id", agentId);
            if (entitySub != null && entitySub.startsWith("spiffe://")) {
                act.put("spiffe_id", entitySub);
            }
            String iss = text(payload, "iss");
            if (iss != null && !iss.isBlank()) {
                act.put("iss", iss);
            }
            return act;
        } catch (Exception ignored) {
            return null;
        }
    }

    private static String text(JsonNode node, String field) {
        JsonNode value = node.get(field);
        return value != null && value.isTextual() ? value.asText() : null;
    }

    private static String pad(String b64) {
        int rem = b64.length() % 4;
        if (rem == 0) {
            return b64;
        }
        return b64 + "====".substring(rem);
    }

    private static List<Map<String, Object>> firstRarFromRequest(
            KeycloakSession session, ClientSessionContext clientSessionCtx) {
        String raw = formParam(session, AUTH_DETAILS_CLAIM);
        if (raw == null || raw.isBlank()) {
            raw = clientNote(clientSessionCtx, PAR_NOTE);
        }
        if (raw == null || raw.isBlank()) {
            return null;
        }
        return parseAuthorizationDetails(raw);
    }

    private static String formParam(KeycloakSession session, String name) {
        try {
            if (session == null || session.getContext() == null || session.getContext().getHttpRequest() == null) {
                return null;
            }
            return session.getContext().getHttpRequest().getDecodedFormParameters().getFirst(name);
        } catch (RuntimeException ignored) {
            return null;
        }
    }

    private static String clientNote(ClientSessionContext ctx, String name) {
        if (ctx == null || ctx.getClientSession() == null) {
            return null;
        }
        return ctx.getClientSession().getNote(name);
    }

    @SuppressWarnings("unchecked")
    private static List<Map<String, Object>> parseAuthorizationDetails(String raw) {
        try {
            JsonNode node = JsonSerialization.mapper.readTree(raw);
            if (node == null || node.isNull()) {
                return null;
            }
            if (node.isArray()) {
                return JsonSerialization.mapper.convertValue(node, List.class);
            }
            if (node.isObject()) {
                Map<String, Object> one = JsonSerialization.mapper.convertValue(node, Map.class);
                List<Map<String, Object>> list = new ArrayList<>();
                list.add(one);
                return list;
            }
        } catch (Exception ignored) {
            return null;
        }
        return null;
    }

    private static boolean isSteppedUp(String acr) {
        try {
            return acr != null && Integer.parseInt(acr) >= STEP_UP_LOA;
        } catch (NumberFormatException ignored) {
            return false;
        }
    }

    private static List<Map<String, Object>> synthesizeFromScopes(ClientSessionContext ctx, boolean steppedUp) {
        if (ctx == null) {
            return null;
        }
        String scope = ctx.getScopeString(true);
        if (scope == null || scope.isBlank()) {
            return null;
        }
        List<Map<String, Object>> details = new ArrayList<>();
        boolean needsTransform = false;
        for (String part : scope.split("\\s+")) {
            if ("users.read".equals(part)) {
                details.add(pathAccess(READ_PATH, List.of("read")));
                needsTransform = true;
            } else if ("users.write".equals(part)) {
                if (steppedUp) {
                    details.add(pathAccess(WRITE_PATH, List.of("read")));
                }
                needsTransform = true;
            }
        }
        if (needsTransform) {
            details.add(pathAccess(TRANSFORM_PATH, List.of("create", "update")));
            details.add(pathAccess(LEASE_REVOKE_PATH, List.of("update")));
        }
        return details;
    }

    private static Map<String, Object> pathAccess(String path, List<String> capabilities) {
        Map<String, Object> entry = new LinkedHashMap<>();
        entry.put("type", RAR_TYPE);
        entry.put("path", path);
        entry.put("capabilities", capabilities);
        return entry;
    }
}
