-- Skenario aturan database. Setiap pemeriksaan yang salah menghentikan uji (ON_ERROR_STOP).
\set ON_ERROR_STOP on
\set QUIET on
create function pg_temp.expect_error(statement text, pattern text) returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'DIHARAPKAN GAGAL (%): %', pattern, statement;
exception when others then
  if sqlerrm like 'DIHARAPKAN GAGAL%' then raise; end if;
  if sqlerrm !~* pattern then raise exception 'Pesan salah untuk %: % (diharapkan ~ %)', statement, sqlerrm, pattern; end if;
end $$;
grant execute on function pg_temp.expect_error(text,text) to anon, authenticated;

insert into auth.users values ('11111111-1111-1111-1111-111111111111'),('22222222-2222-2222-2222-222222222222');
insert into pentol_admins (user_id, role) values ('11111111-1111-1111-1111-111111111111', 'owner');

\echo '• publik: fungsi lama dicabut, tabel tertutup'
set role anon;
select pg_temp.expect_error($$select public.pentol_create_order(gen_random_uuid(),current_date,'x',false,'[]')$$, 'permission denied');
select pg_temp.expect_error($$select * from public.pentol_orders$$, 'permission denied');
reset role;

\echo '• admin: PO, terima bertahap, batas PO'
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select public.pentol_admin_action('purchase','{"batch_code":"B3","supplier":"Pusat","shipping":0,"packaging":0,"other_cost":0,"items":[{"sku":"UR","quantity":10,"unit_cost":23200},{"sku":"JM","quantity":5,"unit_cost":23200}]}');
select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-000000000001','B3',current_date,'[{"sku":"UR","quantity":6}]');
select pg_temp.expect_error($$select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-000000000002','B3',current_date,'[{"sku":"UR","quantity":5}]')$$, 'melampaui sisa PO');
do $$ begin assert (select received from public.pentol_batch_stock where batch_code='B3' and sku='UR') = 6, 'diterima harus 6'; end $$;

\echo '• instal baru: PO contoh BATCH-01/02 punya baris stok dan bisa diterima (B10)'
do $$ begin assert (select count(*) from public.pentol_purchase_items i
  where i.batch_code in ('BATCH-01','BATCH-02') and not exists (select 1 from public.pentol_batch_stock s
  where s.batch_code=i.batch_code and s.sku=i.sku)) = 0, 'PO contoh harus punya baris stok'; end $$;
select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-0000000000b1','BATCH-01',current_date,'[{"sku":"SG","quantity":2}]');
do $$ begin assert (select received from public.pentol_batch_stock where batch_code='BATCH-01' and sku='SG') = 2, 'BATCH-01 SG diterima harus 2'; end $$;
select pg_temp.expect_error($$select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-0000000000b2','BATCH-01',current_date,'[{"sku":"SG","quantity":5}]')$$, 'melampaui sisa PO');

\echo '• integritas stok: tulis langsung ditolak, koreksi wajib alasan'
select pg_temp.expect_error($$update public.pentol_batch_stock set received=50 where batch_code='B3'$$, 'permission denied');
select pg_temp.expect_error($$select public.pentol_correct_received(id,revision,5,current_date,' ') from public.pentol_batch_stock where batch_code='B3' and sku='UR'$$, 'Alasan koreksi');
select pg_temp.expect_error($$select public.pentol_reconcile_with_history('stock',id,revision,'{"reserved":2}','Excel') from public.pentol_batch_stock where batch_code='B3' and sku='UR'$$, 'dicatat sebagai pesanan');

\echo '• pesanan: buat, antar sebagian, bayar, batas bayar, batal dikunci'
select public.pentol_order_action('create','cccccccc-0000-0000-0000-000000000001',null,
  (select jsonb_build_object('date',current_date,'customer','Sari','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',4,'unit_price',36000)))
   from public.pentol_batch_stock where batch_code='B3' and sku='UR'));
select public.pentol_order_action('ship','cccccccc-0000-0000-0000-000000000001',2,
  (select jsonb_build_object('items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',2))) from public.pentol_batch_stock where batch_code='B3' and sku='UR'));
select public.pentol_order_action('pay','cccccccc-0000-0000-0000-000000000001',3,'{"payment_id":"dddddddd-0000-0000-0000-000000000001","date":"2026-11-14","amount":50000}');
do $$ begin assert (select method from public.pentol_payments where id='dddddddd-0000-0000-0000-000000000001') = 'lainnya', 'metode bayar bawaan lainnya'; end $$;
select pg_temp.expect_error($$select public.pentol_order_action('pay','cccccccc-0000-0000-0000-000000000001',4,'{"payment_id":"dddddddd-0000-0000-0000-000000000002","date":"2026-11-14","amount":999999}')$$, 'Nominal melebihi');
select pg_temp.expect_error($$select public.pentol_order_action('cancel','cccccccc-0000-0000-0000-000000000001',4,'{}')$$, 'sebelum pembayaran');
do $$ begin assert (select (reserved, delivered) from public.pentol_batch_stock where batch_code='B3' and sku='UR') = (2, 2), 'terpesan 2 / diantar 2'; end $$;
select public.pentol_correct_received(id,revision,5,current_date,'1 pack rusak') from public.pentol_batch_stock where batch_code='B3' and sku='UR';
do $$ begin assert (select count(*) from public.pentol_reconciliation_history where reason='1 pack rusak') = 1, 'koreksi tercatat'; end $$;

\echo '• operasional: catatan pengiriman, koreksi bayar/antar, batal sisa, opname'
-- Pesanan Sari: 4 UR, sudah diantar 2, bayar 50.000 (dari langkah sebelumnya).
do $$ begin assert (select coalesce(sum(quantity),0) from public.pentol_shipments where order_id='cccccccc-0000-0000-0000-000000000001') = 2, 'pengiriman tercatat 2 pack'; end $$;
select pg_temp.expect_error($$select public.pentol_correct_order('void_pay','cccccccc-0000-0000-0000-000000000001',4,'{"payment_id":"dddddddd-0000-0000-0000-000000000001"}',' ')$$, 'Alasan koreksi');
select pg_temp.expect_error($$select public.pentol_correct_order('void_pay','cccccccc-0000-0000-0000-000000000001',3,'{"payment_id":"dddddddd-0000-0000-0000-000000000001"}','salah ketik')$$, 'sudah berubah');
select public.pentol_correct_order('void_pay','cccccccc-0000-0000-0000-000000000001',4,'{"payment_id":"dddddddd-0000-0000-0000-000000000001"}','salah ketik nominal');
do $$ begin assert (select count(*) from public.pentol_payments where order_id='cccccccc-0000-0000-0000-000000000001') = 0, 'pembayaran terhapus'; end $$;
-- Koreksi antar: 2 -> 1; stok diantar turun, terpesan naik; catatan pengiriman -1.
select pg_temp.expect_error($$select public.pentol_correct_order('unship','cccccccc-0000-0000-0000-000000000001',5,(select jsonb_build_object('stock_id',id,'quantity',3) from public.pentol_batch_stock where batch_code='B3' and sku='UR'),'x')$$, 'harus 1');
select public.pentol_correct_order('unship','cccccccc-0000-0000-0000-000000000001',5,
  (select jsonb_build_object('stock_id',id,'quantity',1) from public.pentol_batch_stock where batch_code='B3' and sku='UR'),'baru 1 yang diantar');
do $$ begin
  assert (select (reserved, delivered) from public.pentol_batch_stock where batch_code='B3' and sku='UR') = (3, 1), 'stok setelah koreksi antar';
  assert (select sum(quantity) from public.pentol_shipments where order_id='cccccccc-0000-0000-0000-000000000001') = 1, 'catatan pengiriman bersih 1';
end $$;
-- Batal sisa: pesanan 4 pack, diantar 1 -> pesanan jadi 1 pack, booking 3 dilepas, selesai antar.
select public.pentol_correct_order('cancel_rest','cccccccc-0000-0000-0000-000000000001',6,'{}','pelanggan batal sisa');
do $$ begin
  assert (select quantity from public.pentol_order_items where order_id='cccccccc-0000-0000-0000-000000000001') = 1, 'jumlah pesanan jadi 1';
  assert (select reserved from public.pentol_batch_stock where batch_code='B3' and sku='UR') = 0, 'booking dilepas';
  assert (select delivered from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000001'), 'pesanan selesai antar';
  assert (select count(*) from public.pentol_reconciliation_history where action in ('void_pay','unship','cancel_rest')) = 3, 'tiga koreksi tercatat';
end $$;
-- Opname: fisik UR = 3 (aplikasi: diterima 5 - diantar 1 = 4) -> diterima jadi 4; JM tetap.
select public.pentol_stock_opname((select jsonb_agg(jsonb_build_object('stock_id',id,'expected_revision',revision,'physical',case when sku='UR' then 3 else received-delivered end)) from public.pentol_batch_stock where batch_code='B3'), 'Opname 14/11');
do $$ begin
  assert (select received from public.pentol_batch_stock where batch_code='B3' and sku='UR') = 4, 'opname menurunkan diterima ke 4';
  assert (select count(*) from public.pentol_reconciliation_history where reason='Opname 14/11') = 1, 'hanya baris yang berbeda dicatat';
end $$;
select pg_temp.expect_error($$select public.pentol_stock_opname('[{"stock_id":"00000000-0000-0000-0000-000000000000","expected_revision":1,"physical":-1}]','x')$$, 'tidak valid');

\echo '• bukan admin ditolak'
select set_config('request.uid','22222222-2222-2222-2222-222222222222',false);
select pg_temp.expect_error($$select public.pentol_order_action('pay','cccccccc-0000-0000-0000-000000000001',4,'{}')$$, 'insufficient_privilege');
reset role;

\echo '• katalog & checkout publik: batas stok, retry, batas global'
set role anon;
do $$ begin assert (select max_qty from public.pentol_catalog_v2() where sku='UR') = 3, 'max_qty UR = 3 (4 diterima - 0 terpesan - 1 diantar)'; end $$;
-- Dengan preorder-2026-11.sql: stok UR 3 + PO B3 masih kurang 4 + PO contoh BATCH-01/02 (7 + 15) = 29.
do $$ begin assert (select max_qty is null and not preorder from public.pentol_catalog_v3() where sku='UR'), 'v3: UR stok + PO, tanpa batas tampil'; end $$;
select pg_temp.expect_error($$select public.pentol_submit_checkout(gen_random_uuid(),'A','081111111111','','','[{"sku":"UR","quantity":30}]')$$, 'tersisa 29 pack');
select public.pentol_submit_checkout('eeeeeeee-0000-0000-0000-000000000001','A','081111111111','','','[{"sku":"UR","quantity":1}]');
select public.pentol_submit_checkout('eeeeeeee-0000-0000-0000-000000000001','A','081111111111','','','[{"sku":"UR","quantity":1}]');
reset role;
do $$ begin assert (select count(*) from public.pentol_inbox) = 1, 'retry tidak menggandakan'; end $$;
insert into public.pentol_inbox(id,customer,phone,area,note,items) select gen_random_uuid(),'P','0899'||g,'','','[]' from generate_series(1,39) g;
set role anon;
select pg_temp.expect_error($$select public.pentol_submit_checkout(gen_random_uuid(),'Z','082222222222','','','[{"sku":"UR","quantity":1}]')$$, 'Antrean pesanan sedang penuh');
reset role;

\echo '• ubah pesanan setelah bayar & antar sebagian: batas antar, batas bayar, tambah varian'
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-000000000003','B3',current_date,'[{"sku":"JM","quantity":5}]');
select public.pentol_order_action('create','cccccccc-0000-0000-0000-000000000002',null,
  (select jsonb_build_object('date',current_date,'customer','Tono','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',2,'unit_price',36000)))
   from public.pentol_batch_stock where batch_code='B3' and sku='UR'));
select public.pentol_order_action('ship','cccccccc-0000-0000-0000-000000000002',2,
  (select jsonb_build_object('items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',1))) from public.pentol_batch_stock where batch_code='B3' and sku='UR'));
select public.pentol_order_action('pay','cccccccc-0000-0000-0000-000000000002',3,'{"payment_id":"dddddddd-0000-0000-0000-000000000009","date":"2026-11-14","amount":30000}');
-- Hapus varian yang sudah diantar: ditolak.
select pg_temp.expect_error($$select public.pentol_edit_order('cccccccc-0000-0000-0000-000000000002',4,
  (select jsonb_build_object('customer','Tono','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',3,'unit_price',36000))) from public.pentol_batch_stock where batch_code='B3' and sku='JM'),'ganti')$$, 'sudah diantar 1 pack');
-- Total di bawah yang sudah dibayar: ditolak.
select pg_temp.expect_error($$select public.pentol_edit_order('cccccccc-0000-0000-0000-000000000002',4,
  (select jsonb_build_object('customer','Tono','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',1,'unit_price',20000))) from public.pentol_batch_stock where batch_code='B3' and sku='UR'),'')$$, 'lebih kecil dari yang sudah dibayar');
-- Kurangi UR ke 1 (= sudah diantar) dan tambah 3 JM.
select public.pentol_edit_order('cccccccc-0000-0000-0000-000000000002',4,jsonb_build_object('customer','Tono','delivery_on',current_date+1,'items',
  (select jsonb_agg(jsonb_build_object('stock_id',id,'quantity',case when sku='UR' then 1 else 3 end,'unit_price',36000)) from public.pentol_batch_stock where batch_code='B3')),'pembeli ganti ke Jamur');
do $$ begin
  assert (select reserved from public.pentol_batch_stock where batch_code='B3' and sku='UR') = 0, 'booking UR dilepas';
  assert (select reserved from public.pentol_batch_stock where batch_code='B3' and sku='JM') = 3, 'booking JM 3';
  assert (select (paid, delivered, revision) from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000002') = (false, false, 5), 'belum lunas, belum selesai, revisi naik';
  assert (select count(*) from public.pentol_order_items where order_id='cccccccc-0000-0000-0000-000000000002') = 2, 'dua varian';
  assert (select count(*) from public.pentol_reconciliation_history where action='edit' and reason='pembeli ganti ke Jamur') = 1, 'perubahan tercatat';
  assert (select sum(quantity) from public.pentol_shipments where order_id='cccccccc-0000-0000-0000-000000000002') = 1, 'catatan antar tidak berubah';
end $$;
select pg_temp.expect_error($$select public.pentol_edit_order('cccccccc-0000-0000-0000-000000000002',4,'{"items":[]}','x')$$, 'sudah berubah');
reset role;

\echo '• tanggal antar: pencatatan terlambat memakai tanggal yang dipilih'
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select public.pentol_order_action('create','cccccccc-0000-0000-0000-000000000003',null,
  (select jsonb_build_object('date',current_date-3,'customer','Uli','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',2,'unit_price',36000)))
   from public.pentol_batch_stock where batch_code='B3' and sku='JM'));
select pg_temp.expect_error($$select public.pentol_ship_order('cccccccc-0000-0000-0000-000000000003',2,'{}',current_date+1)$$, 'masa depan');
select pg_temp.expect_error($$select public.pentol_ship_order('cccccccc-0000-0000-0000-000000000003',2,'{}',current_date-10)$$, 'sebelum tanggal pesanan');
select public.pentol_ship_order('cccccccc-0000-0000-0000-000000000003',2,
  (select jsonb_build_object('items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',2))) from public.pentol_batch_stock where batch_code='B3' and sku='JM'), current_date-2);
do $$ begin
  assert (select shipped_on from public.pentol_shipments where order_id='cccccccc-0000-0000-0000-000000000003') = current_date-2, 'catatan antar bertanggal pilihan';
  assert ((select delivered_at at time zone 'Asia/Jakarta' from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000003')::date) = current_date-2, 'delivered_at ikut tanggal';
  assert (select delivered from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000003'), 'selesai antar';
  assert current_setting('pentol.ship_date', true) = '', 'pengaturan tanggal dibersihkan';
end $$;
reset role;

\echo '• hapus semua transaksi: konfirmasi wajib, harga & admin tetap, invoice mulai dari 1'
select set_config('request.uid','22222222-2222-2222-2222-222222222222',false);
set role authenticated;
select pg_temp.expect_error($$select public.pentol_wipe_transactions('HAPUS SEMUA')$$, 'insufficient_privilege|admin');
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select pg_temp.expect_error($$select public.pentol_wipe_transactions('hapus')$$, 'Konfirmasi salah');
do $$ begin assert (select count(*) from public.pentol_orders) > 0, 'masih ada pesanan sebelum hapus'; end $$;
reset role;
-- Migrasi 16 Nov (perbaikan-temuan-2026-11-16.sql): inbox.converted_order_id -> pesanan, dan tabel biaya harian.
update public.pentol_inbox set converted_order_id = (select id from public.pentol_orders limit 1) where id = 'eeeeeeee-0000-0000-0000-000000000001';
insert into public.pentol_expenses (spent_on, category, amount) values (current_date, 'es_batu', 5000);
set role authenticated;
select public.pentol_wipe_transactions('HAPUS SEMUA');
reset role;
do $$ begin assert (select count(*) from public.pentol_expenses) = 0, 'biaya harian ikut terhapus'; end $$;
set role authenticated;
do $$ begin
  assert (select count(*) from public.pentol_orders) + (select count(*) from public.pentol_payments)
    + (select count(*) from public.pentol_batch_stock) + (select count(*) from public.pentol_purchases)
    + (select count(*) from public.pentol_inbox) + (select count(*) from public.pentol_shipments) = 0, 'semua transaksi terhapus';
  assert (select count(*) from public.pentol_products) = 9, 'harga jual tetap';
  assert (select count(*) from public.pentol_admins) = 1, 'admin tetap';
end $$;
select public.pentol_admin_action('purchase','{"batch_code":"B9","supplier":"Pusat","shipping":0,"packaging":0,"other_cost":0,"items":[{"sku":"UR","quantity":5,"unit_cost":20000}]}');
select public.pentol_order_action('create','cccccccc-0000-0000-0000-000000000099',null,
  (select jsonb_build_object('date',current_date,'customer','Baru','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',1,'unit_price',36000)))
   from public.pentol_batch_stock where batch_code='B9'));
do $$ begin assert (select invoice_no from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000099') = 1, 'invoice mulai dari 1'; end $$;
-- Pre-order (preorder-2026-11.sql): stok bebas UR 0, PO B9 5 pack belum diterima, 1 sudah dibooking admin.
do $$ begin
  assert (select available = 1 and preorder and max_qty = 4 and eta is null from public.pentol_catalog_v3() where sku='UR'), 'UR pre-order, maks 4';
  assert (select available = 0 and not preorder from public.pentol_catalog_v3() where sku='PK'), 'PK tanpa PO tetap habis';
end $$;
select pg_temp.expect_error($$select public.pentol_submit_checkout(gen_random_uuid(),'P','083333333333','','','[{"sku":"UR","quantity":5}]')$$, 'tersisa 4 pack');
select pg_temp.expect_error($$select public.pentol_submit_checkout(gen_random_uuid(),'P','083333333333','','','[{"sku":"PK","quantity":1}]')$$, 'tersisa 0 pack');
select public.pentol_submit_checkout(gen_random_uuid(),'P','083333333333','','','[{"sku":"UR","quantity":4}]');
reset role;
update public.pentol_purchases set expected_on = current_date + 2 where batch_code = 'B9';
do $$ begin assert (select eta from public.pentol_catalog_v3() where sku='UR') = current_date + 2, 'eta dari PO'; end $$;

\echo '• varian dari admin: tambah, ubah, dipakai di PO & stok, katalog v4, sembunyikan, checkout ditolak'
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select pg_temp.expect_error($$select public.pentol_save_product('{"sku":"B","name":"X","price":1000}')$$, 'Kode varian');
select pg_temp.expect_error($$select public.pentol_save_product('{"sku":"BK","name":"Pentol Urat","price":1000}')$$, 'sudah dipakai');
select public.pentol_save_product('{"sku":"bk","name":"Bakso Kuah","size":"10 pcs / pack","category":"Lainnya","price":40000}');
select public.pentol_admin_action('purchase','{"batch_code":"B20","supplier":"Pusat","shipping":0,"packaging":0,"other_cost":0,"items":[{"sku":"BK","quantity":5,"unit_cost":25000}]}');
select public.pentol_receive_purchase('aaaaaaaa-0000-0000-0000-000000000020','B20',current_date,'[{"sku":"BK","quantity":5}]');
reset role;
set role anon;
do $$ begin
  assert (select (name, size, category, available) from public.pentol_catalog_v4() where sku = 'BK') = ('Bakso Kuah'::text, '10 pcs / pack'::text, 'Lainnya'::text, 1::bigint), 'varian baru di katalog';
  assert (select count(*) from public.pentol_catalog_v4()) = 10, 'sepuluh varian';
end $$;
reset role;
set role authenticated;
select public.pentol_save_product('{"sku":"BK","name":"Bakso Kuah","size":"10 pcs / pack","category":"Lainnya","price":42000,"active":false}');
reset role;
set role anon;
do $$ begin
  assert not exists (select 1 from public.pentol_catalog_v4() where sku = 'BK'), 'varian tidak dijual hilang dari katalog';
end $$;
select pg_temp.expect_error($$select public.pentol_submit_checkout(gen_random_uuid(),'Q','084444444444','','','[{"sku":"BK","quantity":1}]')$$, 'Bakso Kuah tidak dijual lagi');
select pg_temp.expect_error($$select public.pentol_save_product('{"sku":"ZZ","name":"Z","price":1}')$$, 'permission denied');
reset role;
do $$ begin assert (select price from public.pentol_products where sku = 'BK') = 42000, 'harga diperbarui'; end $$;
\echo '• peran: admin biasa ditolak untuk aksi super admin, aksi harian tetap bisa'
insert into auth.users values ('33333333-3333-3333-3333-333333333333', 'staf@contoh.com');
update auth.users set email = 'pemilik@contoh.com' where id = '11111111-1111-1111-1111-111111111111';
insert into pentol_admins (user_id) values ('33333333-3333-3333-3333-333333333333');
do $$ begin
  assert (select role from public.pentol_admins where user_id = '33333333-3333-3333-3333-333333333333') = 'admin', 'admin baru = karyawan';
  assert to_regprocedure('public.pentol_save_product_inner(jsonb)') is not null, 'fungsi asli dipindah (juga setelah file lama dijalankan ulang)';
  assert (select prosrc from pg_proc where oid = to_regprocedure('public.pentol_save_product(jsonb)')) like '%pentol_assert_owner%', 'pembungkus terpasang';
end $$;
set role authenticated;
select set_config('request.uid','33333333-3333-3333-3333-333333333333',false);
do $$ begin assert public.pentol_my_role() = 'admin', 'peran terbaca'; end $$;
select pg_temp.expect_error($$select * from public.pentol_team()$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_wipe_transactions('HAPUS SEMUA')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_save_product('{"sku":"ZZ","name":"Z","price":1}')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_admin_action('price','{"sku":"UR","price":1}')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_stock_opname('[]','x')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_correct_received(gen_random_uuid(),1,1,current_date,'x')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_reconcile_with_history('stock',gen_random_uuid(),1,'{}','x')$$, 'Khusus super admin');
select pg_temp.expect_error($$select public.pentol_save_product_inner('{"sku":"ZZ","name":"Z","price":1}')$$, 'permission denied');
select public.pentol_admin_action('purchase','{"batch_code":"B30","supplier":"Pusat","shipping":0,"packaging":0,"other_cost":0,"items":[{"sku":"UR","quantity":5,"unit_cost":20000}]}');
select public.pentol_order_action('create','cccccccc-0000-0000-0000-000000000098',null,
  (select jsonb_build_object('date',current_date,'customer','Staf','items',jsonb_build_array(jsonb_build_object('stock_id',id,'quantity',1,'unit_price',40000)))
   from public.pentol_batch_stock where sku='BK' limit 1));
reset role;
do $$ begin
  assert exists (select 1 from public.pentol_purchases where batch_code = 'B30'), 'karyawan tetap bisa catat PO';
  assert exists (select 1 from public.pentol_orders where customer = 'Staf'), 'karyawan tetap bisa catat pesanan';
  assert (select price from public.pentol_products where sku = 'UR') <> 1, 'harga tidak berubah';
end $$;
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
do $$ begin assert public.pentol_my_role() = 'owner', 'pemilik = super admin'; end $$;
do $$ begin
  assert (select array_agg(email order by email) from public.pentol_team()) = array['pemilik@contoh.com','staf@contoh.com'], 'daftar tim dengan email';
end $$;
select public.pentol_admin_action('price','{"sku":"UR","price":37000}');
reset role;
do $$ begin assert (select price from public.pentol_products where sku = 'UR') = 37000, 'super admin bisa ubah harga'; end $$;
\echo '• koreksi pada pesanan lama "lunas" tanpa catatan bayar: tetap lunas'
update public.pentol_orders set paid = true where id = 'cccccccc-0000-0000-0000-000000000098';
set role authenticated;
select set_config('request.uid','11111111-1111-1111-1111-111111111111',false);
select public.pentol_order_action('ship','cccccccc-0000-0000-0000-000000000098',(select revision from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000098'),
  (select jsonb_build_object('items',jsonb_build_array(jsonb_build_object('stock_id',stock_id,'quantity',1))) from public.pentol_order_items where order_id='cccccccc-0000-0000-0000-000000000098'));
select public.pentol_correct_order('unship','cccccccc-0000-0000-0000-000000000098',(select revision from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000098'),
  (select jsonb_build_object('stock_id',stock_id,'quantity',1) from public.pentol_order_items where order_id='cccccccc-0000-0000-0000-000000000098'),'salah catat antar');
reset role;
do $$ begin assert (select paid from public.pentol_orders where id='cccccccc-0000-0000-0000-000000000098'), 'pesanan lunas lama tetap lunas setelah koreksi antar'; end $$;
\echo 'SQL: semua pemeriksaan lolos.'
