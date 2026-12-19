INSERT INTO accounts (holder, account_type, balance)
SELECT v.holder, v.account_type, v.balance
FROM (VALUES
        ('Rahul Sharma',  'SAVINGS', 125000.50),
        ('Priya Iyer',    'SALARY',   84250.00),
        ('Arjun Mehta',   'CURRENT', 560300.75),
        ('Sneha Kulkarni','SAVINGS',  23999.10)
     ) AS v(holder, account_type, balance)
WHERE NOT EXISTS (SELECT 1 FROM accounts);
