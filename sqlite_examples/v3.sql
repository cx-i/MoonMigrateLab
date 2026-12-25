CREATE TABLE customers(id TEXT PRIMARY KEY);
INSERT INTO customers VALUES ('C-1'), ('C-2');
CREATE TABLE orders(id TEXT PRIMARY KEY, customer_id TEXT NOT NULL REFERENCES customers(id), amount_cents INTEGER NOT NULL, note TEXT);
INSERT INTO orders VALUES ('O-101','C-1',900,NULL), ('O-102','C-2',2100,'');
CREATE INDEX orders_customer ON orders(customer_id);
