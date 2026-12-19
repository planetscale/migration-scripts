CREATE SCHEMA billing;
CREATE TABLE billing.orders (
    id bigint PRIMARY KEY,
    user_id bigint
);
INSERT INTO billing.orders (id, user_id) VALUES
    (2083990622404087451, 100),
    (2083990622404087452, 101),
    (2083990622404087460, 102);
ALTER TABLE billing.orders SET (autovacuum_enabled = false);
