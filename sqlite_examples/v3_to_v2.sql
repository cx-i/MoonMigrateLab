DROP INDEX orders_customer;
UPDATE orders SET amount_cents=1000 WHERE id='O-101';
UPDATE orders SET amount_cents=2000 WHERE id='O-102';
