\connect users
CREATE TABLE IF NOT EXISTS users (
  id                 SERIAL PRIMARY KEY,
  first_name         TEXT NOT NULL,
  last_name          TEXT NOT NULL,
  ssn                TEXT,
  phone              TEXT,
  email              TEXT UNIQUE NOT NULL,
  credit_card_number TEXT,
  ip_address         TEXT
);
