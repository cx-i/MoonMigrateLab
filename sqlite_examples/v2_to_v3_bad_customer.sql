UPDATE orders SET amount_cents=900 WHERE id='O-101';
UPDATE orders SET amount_cents=2100 WHERE id='O-102';
CREATE INDEX orders_customer ON orders(customer_id);

UPDATE orders SET customer_id='C-1' WHERE id='O-102';
