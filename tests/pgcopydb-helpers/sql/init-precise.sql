CREATE TABLE billing.prices (
    id bigint PRIMARY KEY,
    amount numeric(38,18)
);
INSERT INTO billing.prices (id, amount) VALUES (1, 12345.678901234567890124);
