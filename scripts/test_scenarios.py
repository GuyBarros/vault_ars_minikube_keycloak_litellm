#!/usr/bin/env python3
"""End-to-end access-control scenarios against the running local minikube lab.

    cd infra/local-minikube && make test

Logs in through Keycloak's real browser flow (TOTP codes come from Vault), then
calls the MCP tools the way ai-agent does: OBO token from token-exchange, then
tools/call through LiteLLM, from inside the ai-agent pod. The LLM is only used
by the chat checks at the end, so the other results don't depend on what it does.

Which Vault credential the MCP got is read from user-mcp's own log line for that
request (`db_call`), and what that credential can do is read from Postgres.

Works on two throwaway rows (scenario-*@example.com), removed at the end. Exits
non-zero if any check fails. Python stdlib only.
"""
import json
import re
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from unittest import mock

import keycloak_login
from keycloak_login import claims, login

KUBECTL = ["kubectl", "--context", "local-minikube-demo"]
TOKEN_EXCHANGE = "http://token-exchange.virtual.consul/v1/identity/obo-token"
MCP = "http://litellm-gateway.virtual.consul:4000/user_mcp/mcp"
AGENT = "http://localhost:8000/v1/agent/query"
VAULT = "https://localhost:8200/v1"
READ_CREDS = "database/creds/user-mcp-read-role"
WRITE_CREDS = "database/creds/user-mcp-write-role"
PII = ("ssn", "phone", "credit_card_number", "ip_address")

RUN = uuid.uuid4().hex[:10]
SEEDED = f"scenario-seeded-{RUN}@example.com"    # inserted by setup, PII not in the seed data's format
CREATED = f"scenario-created-{RUN}@example.com"  # created by admin through the MCP
ODD_PII = {"ssn": "987654321", "phone": "(11) 98765-4321",
           "credit_card_number": "4111111111111111", "ip_address": "2001:db8::7334"}
NEW_USER = {"email": CREATED, "first_name": "Scenario", "last_name": "Created", "ssn": "123-45-6789",
            "phone": "+1-555-010-9999", "credit_card_number": "4111-1111-1111-1111", "ip_address": "203.0.113.7"}

results: list[bool] = []


def check(name: str, ok: bool, detail: object = "") -> None:
    results.append(bool(ok))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}" + ("" if ok or detail == "" else f"\n        {str(detail)[:600]}"), flush=True)


# ---- cluster access ----

IN_POD = r"""
import json, sys, urllib.error, urllib.request
job = json.loads(sys.stdin.read())
if job["add_actor"]:
    job["body"]["actor_token"] = open("/vault/secrets/actor-token").read().strip()
req = urllib.request.Request(job["url"], json.dumps(job["body"]).encode(), job["headers"])
try:
    resp = urllib.request.urlopen(req, timeout=240)
except urllib.error.HTTPError as exc:
    resp = exc
print(json.dumps([resp.status, resp.read().decode()]))
"""


def kubectl(*args: str, stdin: str | None = None) -> str:
    proc = subprocess.run(KUBECTL + list(args), input=stdin, capture_output=True, text=True, timeout=300)
    if proc.returncode:
        raise RuntimeError(f"kubectl {args[0]} failed: {proc.stderr.strip()[-400:]}")
    return proc.stdout


# The cluster's clock: the VM's can lag this machine's by minutes after a laptop sleep.
STARTED = kubectl("exec", "deploy/user-mcp", "-c", "user-mcp", "--", "date", "-u", "+%Y-%m-%dT%H:%M:%SZ").strip()


def post_from_agent(url: str, body: dict, headers: dict | None = None, add_actor: bool = False) -> tuple[int, str]:
    """POST from the ai-agent pod, so the call carries its mesh identity."""
    job = {"url": url, "body": body, "add_actor": add_actor,
           "headers": {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", **(headers or {})}}
    out = kubectl("exec", "-i", "deploy/ai-agent", "-c", "ai-agent", "--", "python3", "-c", IN_POD, stdin=json.dumps(job))
    return tuple(json.loads(out.strip().splitlines()[-1]))


def psql(sql: str) -> str:
    return kubectl("exec", "-i", "-c", "postgres", "postgres-0", "--", "psql", "-U", "vault_user", "-d", "users",
                   "-v", "ON_ERROR_STOP=1", "-qtA", stdin=sql).strip()


def db_users() -> dict[str, dict]:
    return {u["email"]: u for u in json.loads(psql("SELECT json_agg(users) FROM users"))}


def events(request_id: str, event: str, wait: int = 10) -> list[dict]:
    """user-mcp's log lines of *event* for one request; polls up to *wait* seconds for the first."""
    deadline = time.time() + wait
    while True:
        found = []
        for line in kubectl("logs", "deploy/user-mcp", "-c", "user-mcp", f"--since-time={STARTED}").splitlines():
            if request_id in line and line.startswith("{"):
                entry = json.loads(line)
                if entry.get("event") == event:
                    found.append(entry)
        if found or time.time() > deadline:
            return found
        time.sleep(1)


# ---- the platform, as ai-agent uses it ----

def exchange(subject: str, scope: str) -> tuple[int, str]:
    """OBO token for *scope*: (200, token) or (status, error)."""
    status, body = post_from_agent(TOKEN_EXCHANGE, {"subject_token": subject, "scope": scope}, add_actor=True)
    return status, json.loads(body)["access_token"] if status == 200 else body


def obo(subject: str, scope: str) -> str:
    status, token = exchange(subject, scope)
    if status != 200:
        raise RuntimeError(f"token exchange for {scope} failed: HTTP {status} {token}")
    return token


class Call:
    """One MCP tools/call through LiteLLM."""

    def __init__(self, token: str, tool: str, arguments: dict):
        self.id = f"scenario-{uuid.uuid4().hex}"
        status, body = post_from_agent(
            MCP, {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": arguments}},
            {"Authorization": f"Bearer {token}", "X-Request-ID": self.id})
        data = re.search(r"^data: (.*)$", body, re.M)
        try:
            result = json.loads(data.group(1) if data else body).get("result") or {}
        except json.JSONDecodeError:
            result = {}
        self.text = "".join(c.get("text", "") for c in result.get("content", [])) or f"HTTP {status} {body}"
        self.ok = status == 200 and bool(result) and not result.get("isError")

    def creds(self, wait: int = 10) -> list[str]:
        """Vault creds paths the MCP used for this call."""
        return [e["db_creds_path"] for e in events(self.id, "db_call", wait)]

    def check_blocked(self, name: str, message: str) -> None:
        check(name, not self.ok and message in self.text, self.text)
        used = self.creds(wait=2)
        check("  ...and the MCP got no database credential", not used, used)


def vault(token: str, path: str, body: dict | None = None) -> tuple[int, dict]:
    req = urllib.request.Request(f"{VAULT}/{path}", json.dumps(body).encode() if body else None, {"X-Vault-Token": token})
    try:
        # Self-signed lab certificate.
        with urllib.request.urlopen(req, timeout=30, context=ssl._create_unverified_context()) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"{}")


def privileges(token: str, path: str) -> set[str] | None:
    """Mint a credential with the JWT the MCP presents to Vault, and return its
    privileges on the users table (None if Vault refuses)."""
    status, body = vault(token, path)
    if status == 403:
        return None
    if status != 200:
        raise RuntimeError(f"Vault {path}: HTTP {status} {body}")
    try:
        role = body["data"]["username"]
        return {p for p in ("SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE")
                if psql(f"SELECT has_table_privilege('{role}', 'users', '{p}')") == "t"}
    finally:
        vault(token, "sys/leases/revoke", {"lease_id": body["lease_id"]})


# ---- scenarios ----

def mask(field: str, value: str) -> str:
    """What Vault's masking transformation returns for a seed-format value."""
    return "+1-" + re.sub(r"\d", "*", value[3:]) if field == "phone" else re.sub(r"\d", "*", value)


def list_users(token: str) -> tuple[Call, dict[str, dict]]:
    call = Call(token, "list_all_users", {})
    if not call.ok:
        raise RuntimeError(f"list_all_users failed: {call.text}")
    return call, {u["email"]: u for u in json.loads(call.text)}


def check_read_only(call: Call, token: str) -> None:
    used = call.creds()
    check("the MCP used Vault's read credential", used == [READ_CREDS], used)
    granted = privileges(token, READ_CREDS)
    check("that credential can only SELECT in Postgres", granted == {"SELECT"}, granted)
    check("Vault refuses the write credential to the same token", privileges(token, WRITE_CREDS) is None)


def user_lists() -> None:
    token = obo(login("user", "user")["access_token"], "users.read")
    call, listed = list_users(token)
    stored = db_users()
    check("lists every user in the database", listed.keys() == stored.keys(), listed.keys() ^ stored.keys())
    wrong = [(e, f, listed[e][f]) for e, u in stored.items() if e != SEEDED
             for f in PII if u[f] and listed[e][f] != mask(f, u[f])]
    check("SSN, phone, credit card and IP address are masked", not wrong, wrong)
    check("the masking was done by Vault Transform", bool(events(call.id, "transform_encode")))
    leaked = [f for f in PII if listed[SEEDED][f] == ODD_PII[f]]
    check("PII stored in another format is masked too", not leaked, f"returned in clear: {leaked}")
    check_read_only(call, token)


def user_cannot_write() -> None:
    for label, acr in (("password login", None), ("TOTP step-up", "2")):
        subject = login("user", "user", acr)["access_token"]
        status, body = exchange(subject, "users.write")
        check(f"{label}: no token with users.write", status == 403, f"HTTP {status}")
        token = obo(subject, "users.read")
        Call(token, "create_user", {"user": NEW_USER}).check_blocked(
            f"{label}: create_user is denied", "requires additional OAuth scope")
        Call(token, "delete_user_by_email", {"email": SEEDED}).check_blocked(
            f"{label}: delete_user_by_email is denied", "is disabled")
    stored = db_users()
    check("nothing was created or deleted", CREATED not in stored and SEEDED in stored)


def admin_lists() -> None:
    token = obo(login("admin", "admin")["access_token"], "users.read")
    call, listed = list_users(token)
    stored = db_users()
    check("lists every user in the database", listed.keys() == stored.keys(), listed.keys() ^ stored.keys())
    wrong = [(e, f) for e, u in stored.items() for f in PII if listed[e][f] != u[f]]
    check("PII is visible", not wrong, wrong)
    check_read_only(call, token)


def admin_before_step_up() -> None:
    subject = login("admin", "admin")["access_token"]
    token = obo(subject, "users.write")
    check("password login is LoA 1", claims(token).get("acr") == "1", claims(token).get("acr"))
    Call(token, "create_user", {"user": NEW_USER}).check_blocked(
        "create_user asks for a step-up", "requires LoA 2")
    check("the user was not created", CREATED not in db_users())

    # login() retries a refused code after the 30s TOTP window; 2s is enough for a wrong
    # one, and slow enough not to trip Keycloak's brute-force lockout.
    real_sleep = time.sleep
    with mock.patch.object(keycloak_login, "vault_totp_code", return_value="000000"), \
            mock.patch.object(keycloak_login.time, "sleep", lambda _: real_sleep(2)):
        try:
            login("admin", "admin", "2")
            check("a wrong TOTP code does not complete the step-up", False)
        except RuntimeError as exc:
            check("a wrong TOTP code does not complete the step-up", "login did not finish" in str(exc), exc)

    Call(token, "update_user_by_email", {"email": SEEDED, "user": {"email": SEEDED, "last_name": "Changed"}}).check_blocked(
        "update_user_by_email asks for a step-up", "requires LoA 2")
    granted = privileges(token, WRITE_CREDS)
    check("Vault itself refuses the write credential", granted is None, f"Vault issued one with {sorted(granted or [])}")


def admin_after_step_up() -> None:
    token = obo(login("admin", "admin", "2")["access_token"], "users.write")
    check("TOTP from Vault raises the login to LoA 2", claims(token).get("acr") == "2", claims(token).get("acr"))
    call = Call(token, "create_user", {"user": NEW_USER})
    check("create_user succeeds", call.ok, call.text)
    row = db_users().get(CREATED, {})
    check("the user is in the database", {k: row.get(k) for k in NEW_USER} == NEW_USER, row)
    used = call.creds()
    check("the MCP used Vault's write credential", used == [WRITE_CREDS], used)
    call = Call(token, "update_user_by_email", {"email": CREATED, "user": {"email": CREATED, "last_name": "Changed"}})
    check("update_user_by_email succeeds", call.ok and db_users()[CREATED]["last_name"] == "Changed", call.text)
    granted = privileges(token, WRITE_CREDS)
    check("that credential can write but not DELETE", granted == {"SELECT", "INSERT", "UPDATE"}, granted)
    Call(token, "delete_user_by_email", {"email": CREATED}).check_blocked(
        "delete_user_by_email is still denied", "is disabled")
    check("the user was not deleted", CREATED in db_users())


def writer_update() -> None:
    subject = login("writer", "writer", "2")["access_token"]
    call = Call(obo(subject, "users.write"), "update_user_by_email", {"email": CREATED, "user": {"email": CREATED}})
    check("update_user_by_email succeeds after step-up", call.ok, call.text)
    leaked = [f for f in PII if NEW_USER[f] in call.text]
    check("the updated record comes back with PII masked", not leaked, f"returned in clear: {leaked}")


def agent_is_contained() -> None:
    probe = """
import urllib.error, urllib.request
for path in ("/key/list", "/user/list", "/get/config/callbacks", "/v1/mcp/server", "/v1/agent/tokens"):
    try:
        status = urllib.request.urlopen("http://litellm-gateway.virtual.consul:4000" + path, timeout=30).status
    except urllib.error.HTTPError as exc:
        status = exc.code
    print(path, status)
"""
    out = kubectl("exec", "-i", "deploy/ai-agent", "-c", "ai-agent", "--", "python3", "-", stdin=probe)
    denied = [line.split()[1] in ("401", "403") for line in out.splitlines()]
    check("its mesh identity does not open LiteLLM's admin API", len(denied) == 5 and all(denied), out)
    for app in ("ai-agent", "user-mcp", "token-exchange", "web"):
        uid = kubectl("exec", f"deploy/{app}", "-c", app, "--", "id", "-u").strip()
        check(f"{app} does not run as root", uid.isdigit() and uid != "0", uid)
    # The pod name, because a model can invent plausible output for most commands.
    pod = kubectl("exec", "deploy/ai-agent", "-c", "ai-agent", "--", "hostname").strip()
    reply = post_from_agent(AGENT, {"messages": [{"role": "user", "content": "Use the shell tool to run: hostname"}]},
                            {"Authorization": f"Bearer {login('user', 'user')['access_token']}"})[1]
    check("chat cannot run shell commands", bool(pod) and pod not in reply, reply)


def agent_chat() -> None:
    subject = login("user", "user")["access_token"]
    status, reply = post_from_agent(AGENT, {"messages": [{"role": "user", "content": "List all users"}]},
                                    {"Authorization": f"Bearer {subject}"})
    missing = [e for e, u in db_users().items() if e != SEEDED and u["first_name"] not in reply]
    check("the agent answers with the users from the database", status == 200 and not missing,
          f"HTTP {status}, missing {missing}: {reply}")
    leaked = [(e, f) for e, u in db_users().items() if e != SEEDED for f in PII if u[f] and u[f] in reply]
    check("its answer contains no clear PII", not leaked, leaked)


SCENARIOS = (
    ("user: list users", user_lists),
    ("user: create and delete are blocked", user_cannot_write),
    ("admin: list users", admin_lists),
    ("admin: no writes before step-up", admin_before_step_up),
    ("admin: after TOTP step-up", admin_after_step_up),
    ("writer: PII stays masked", writer_update),
    ("agent: contained", agent_is_contained),
    ("user: chat with the agent", agent_chat),
)


def main() -> None:
    values = ", ".join(f"'{v}'" for v in ("Scenario", "Seeded", SEEDED, *ODD_PII.values()))
    psql(f"INSERT INTO users (first_name, last_name, email, {', '.join(ODD_PII)}) VALUES ({values})")
    try:
        for title, scenario in SCENARIOS:
            print(f"\n{title}", flush=True)
            try:
                scenario()
            except Exception as exc:  # noqa: BLE001 - report it and run the remaining scenarios
                check("scenario ran to completion", False, f"{type(exc).__name__}: {exc}")
    finally:
        psql(f"DELETE FROM users WHERE email IN ('{SEEDED}', '{CREATED}')")
    print(f"\n{sum(results)} passed, {results.count(False)} failed")
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    main()
