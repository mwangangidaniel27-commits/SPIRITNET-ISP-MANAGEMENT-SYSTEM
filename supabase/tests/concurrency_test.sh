#!/usr/bin/env bash
# Concurrency tests: duplicate/parallel callbacks and parallel purchases must never double-credit,
# double-extend or deadlock. Needs real parallel sessions, so data is committed to the scratch DB.
set -euo pipefail
DB="${1:?database name}"
q() { psql -qAt -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
fail() { echo "CONCURRENCY FAIL: $1"; exit 1; }

T=$(q "insert into tenants(name, slug) values ('Conc ISP','conc-isp') returning id" | head -1)
q "insert into plans(tenant_id,name,service,price,duration_minutes) values ('$T','Day','hotspot',50,1440),('$T','Month','pppoe',2000,43200)" >/dev/null
DAY=$(q "select id from plans where tenant_id='$T' and name='Day'")
MONTH=$(q "select id from plans where tenant_id='$T' and name='Month'")

# 1) the same STK callback delivered 10 times at once
P=$(q "insert into payments(tenant_id,provider,amount,expected_amount,phone,intent) values ('$T','mpesa_stk',50,50,'254711111111','{\"kind\":\"hotspot\",\"plan_id\":\"$DAY\"}') returning id" | head -1)
for i in $(seq 10); do q "select complete_payment('$P','RCPTCONC01',50,'254711111111')" >/dev/null & done; wait
n=$(q "select count(*) from service_accounts where tenant_id='$T' and username='254711111111'")
h=$(q "select round(extract(epoch from expires_at - now())/3600) from service_accounts where tenant_id='$T' and username='254711111111'")
[ "$n" = 1 ] && [ "$h" = 24 ] || fail "parallel duplicate STK callback (accounts=$n hours=$h)"
echo "PASS parallel duplicate STK callback applied once"

# 2) the same C2B TransID delivered 10 times at once
C=$(q "insert into customers(tenant_id,account_no,full_name,phone) values ('$T','CC001','Conc Cust','254722222222') returning id" | head -1)
q "insert into service_accounts(tenant_id,customer_id,service,username,password,plan_id) values ('$T','$C','pppoe','concpp','concpass','$MONTH')" >/dev/null
for i in $(seq 10); do q "select ingest_external_payment('$T','mpesa_c2b','CONCC2B001',500,'0722222222','CC001',null,'{}')" >/dev/null 2>&1 & done; wait
b=$(q "select balance from customers where id='$C'")
k=$(q "select count(*) from payments where reference='CONCC2B001'")
[ "$b" = "500.00" ] && [ "$k" = 1 ] || fail "parallel duplicate C2B (balance=$b rows=$k)"
echo "PASS parallel duplicate C2B credited once"

# 3) five different purchases for the same phone at once: one account, time adds up exactly
for i in 1 2 3 4 5; do
  q "with p as (insert into payments(tenant_id,provider,amount,expected_amount,phone,intent) values ('$T','mpesa_stk',50,50,'254733333333','{\"kind\":\"hotspot\",\"plan_id\":\"$DAY\"}') returning id) select complete_payment(id, 'RCPTPAR00$i', 50, '254733333333') from p" >/dev/null &
done; wait
n=$(q "select count(*) from service_accounts where tenant_id='$T' and username='254733333333'")
h=$(q "select round(extract(epoch from expires_at - now())/3600) from service_accounts where tenant_id='$T' and username='254733333333'")
[ "$n" = 1 ] && [ "$h" = 120 ] || fail "parallel purchases same phone (accounts=$n hours=$h, want 1/120)"
echo "PASS parallel purchases for one phone: one account, 5 x 24h"

# 4) four different payments for one PPPoE customer at once: one renewal, rest in wallet, ledger consistent
for i in 1 2 3 4; do q "select ingest_external_payment('$T','mpesa_c2b','CONCREN00$i',2000,'0722222222','CC001',null,'{}')" >/dev/null & done; wait
b=$(q "select balance from customers where id='$C'")
ok=$(q "select (select sum(amount) from wallet_transactions where customer_id='$C') = (select balance from customers where id='$C')")
r=$(q "select count(*) from wallet_transactions where customer_id='$C' and kind='renewal'")
[ "$b" = "6500.00" ] && [ "$ok" = t ] && [ "$r" = 1 ] || fail "parallel renewals (balance=$b ledger=$ok renewals=$r)"
echo "PASS parallel payments: single renewal, ledger consistent, no deadlock"
echo "ALL CONCURRENCY TESTS PASSED"
