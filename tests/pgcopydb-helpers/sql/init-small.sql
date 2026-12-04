CREATE SCHEMA billing;
CREATE TABLE billing.orders (
    id bigint PRIMARY KEY,
    user_id bigint
);
INSERT INTO billing.orders (id, user_id) VALUES
    (1, 10),
    (2, 20),
    (100, 200);
ALTER TABLE billing.orders SET (autovacuum_enabled = false);
