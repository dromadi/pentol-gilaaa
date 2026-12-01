-- Peran admin: super admin (pemilik) dan admin (karyawan). Lihat docs/EVALUASI-FITUR-2026-11.md, "Super admin & admin".
-- Aman dijalankan ulang. Jalankan SETELAH semua file lain (terakhir: varian-2026-11.sql).
-- Bila nanti salah satu file SQL lama dijalankan ulang, jalankan ulang file ini sesudahnya.
--
-- 1. pentol_admins.role: 'owner' (super admin) atau 'admin' (karyawan, bawaan untuk admin baru).
--    Pertama kali dijalankan: semua admin yang sudah ada menjadi super admin (sebelumnya memang punya akses penuh).
-- 2. Khusus super admin (ditolak database bila dipanggil admin biasa):
--    hapus semua transaksi, ubah harga, tambah/ubah/sembunyikan varian, koreksi stok diterima,
--    hitung stok (opname), dan Rekonsiliasi Excel.
--    Caranya: fungsi asli diganti nama menjadi ..._inner (tidak bisa dipanggil langsung), lalu fungsi
--    bernama sama memeriksa peran dulu sebelum meneruskan.
-- 3. pentol_my_role(): peran akun yang sedang masuk, untuk menyembunyikan menu di aplikasi.
-- 4. pentol_team(): email & peran semua admin (khusus super admin), agar Riwayat Perubahan menampilkan pencatatnya.
--
-- Menambah karyawan (setelah akunnya dibuat di Authentication → Users → Add user):
--   insert into public.pentol_admins (user_id, role)
--   select id, 'admin' from auth.users where email = 'email-karyawan@contoh.com';
-- Menjadikan super admin:   update public.pentol_admins set role = 'owner' where user_id = (select id from auth.users where email = '...');
-- Mencabut akses:           delete from public.pentol_admins where user_id = (select id from auth.users where email = '...');
begin;

alter table public.pentol_admins add column if not exists role text not null default 'admin';
alter table public.pentol_admins drop constraint if exists pentol_admins_role_check;
alter table public.pentol_admins add constraint pentol_admins_role_check check (role in ('owner', 'admin'));
update public.pentol_admins set role = 'owner'
where not exists (select 1 from public.pentol_admins where role = 'owner');

create or replace function public.pentol_assert_owner() returns void
language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from public.pentol_admins where user_id = (select auth.uid()) and role = 'owner') then
    raise exception 'Khusus super admin. Minta pemilik toko untuk mengerjakannya.';
  end if;
end $$;
revoke all on function public.pentol_assert_owner() from public, anon, authenticated;

create or replace function public.pentol_my_role() returns text
language sql stable security definer set search_path = '' as $$
  select role from public.pentol_admins where user_id = (select auth.uid())
$$;
revoke all on function public.pentol_my_role() from public, anon, authenticated;
grant execute on function public.pentol_my_role() to authenticated;

create or replace function public.pentol_team() returns table(user_id uuid, email text, role text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  return query select a.user_id, u.email::text, a.role
    from public.pentol_admins a join auth.users u on u.id = a.user_id order by a.role desc, u.email;
end $$;
revoke all on function public.pentol_team() from public, anon, authenticated;
grant execute on function public.pentol_team() to authenticated;

-- Pindahkan fungsi asli ke ..._inner. Bila fungsi asli tertimpa (file lama dijalankan ulang), versi barunya
-- yang dipindahkan, jadi isi terbaru tetap dipakai.
do $$
declare
  f text;
  inner_name text;
begin
  foreach f in array array['pentol_wipe_transactions(text)', 'pentol_save_product(jsonb)',
    'pentol_correct_received(uuid,integer,integer,date,text)', 'pentol_stock_opname(jsonb,text)',
    'pentol_reconcile_with_history(text,uuid,integer,jsonb,text)', 'pentol_admin_action(text,jsonb)']
  loop
    if to_regprocedure('public.' || f) is null then
      raise exception 'Fungsi % belum ada. Jalankan dulu file SQL sebelumnya (urutan di admin/README.md).', f;
    end if;
    if (select prosrc from pg_proc where oid = to_regprocedure('public.' || f)) not like '%pentol_assert_owner%' then
      inner_name := split_part(f, '(', 1) || '_inner';
      execute 'drop function if exists public.' || inner_name || '(' || split_part(f, '(', 2);
      execute format('alter function public.%s rename to %I', f, inner_name);
      execute 'revoke all on function public.' || inner_name || '(' || split_part(f, '(', 2) || ' from public, anon, authenticated';
    end if;
  end loop;
end $$;

create or replace function public.pentol_wipe_transactions(confirm_text text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  return public.pentol_wipe_transactions_inner(confirm_text);
end $$;

create or replace function public.pentol_save_product(payload jsonb) returns text
language plpgsql security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  return public.pentol_save_product_inner(payload);
end $$;

create or replace function public.pentol_correct_received(
  stock_id uuid, expected_revision integer, new_received integer, new_received_on date, change_reason text
) returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  perform public.pentol_correct_received_inner(stock_id, expected_revision, new_received, new_received_on, change_reason);
end $$;

create or replace function public.pentol_stock_opname(counts jsonb, change_reason text) returns integer
language plpgsql security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  return public.pentol_stock_opname_inner(counts, change_reason);
end $$;

create or replace function public.pentol_reconcile_with_history(
  change_type text, target uuid, expected_revision integer, payload jsonb, change_reason text
) returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.pentol_assert_owner();
  perform public.pentol_reconcile_with_history_inner(change_type, target, expected_revision, payload, change_reason);
end $$;

-- Harga khusus super admin; aksi lain (catat PO, abaikan permintaan katalog) tetap untuk semua admin.
create or replace function public.pentol_admin_action(action text, payload jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if action = 'price' then perform public.pentol_assert_owner(); end if;
  perform public.pentol_admin_action_inner(action, payload);
end $$;

revoke all on function public.pentol_wipe_transactions(text) from public, anon, authenticated;
revoke all on function public.pentol_save_product(jsonb) from public, anon, authenticated;
revoke all on function public.pentol_correct_received(uuid,integer,integer,date,text) from public, anon, authenticated;
revoke all on function public.pentol_stock_opname(jsonb,text) from public, anon, authenticated;
revoke all on function public.pentol_reconcile_with_history(text,uuid,integer,jsonb,text) from public, anon, authenticated;
revoke all on function public.pentol_admin_action(text,jsonb) from public, anon, authenticated;
grant execute on function public.pentol_wipe_transactions(text) to authenticated;
grant execute on function public.pentol_save_product(jsonb) to authenticated;
grant execute on function public.pentol_correct_received(uuid,integer,integer,date,text) to authenticated;
grant execute on function public.pentol_stock_opname(jsonb,text) to authenticated;
grant execute on function public.pentol_reconcile_with_history(text,uuid,integer,jsonb,text) to authenticated;
grant execute on function public.pentol_admin_action(text,jsonb) to authenticated;

notify pgrst, 'reload schema';
commit;
