CREATE TABLE IF NOT EXISTS accounts (
    id           SERIAL PRIMARY KEY,
    holder       VARCHAR(100)   NOT NULL,
    account_type VARCHAR(20)    NOT NULL,
    balance      NUMERIC(15, 2) NOT NULL
);
