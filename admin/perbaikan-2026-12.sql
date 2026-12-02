-- Perbaikan bug 2 Des 2026 (lihat docs/EVALUASI-FITUR-2026-11.md, "Perburuan bug ketiga"). Aman dijalankan ulang.
-- Jalankan SETELAH operasional-2026-11.sql (urutan bebas terhadap file lain).
--
-- pentol_correct_order: Koreksi antar / Batal sisa pada pesanan lama yang ditandai lunas tanpa catatan
-- pembayaran membuatnya kembali "belum bayar" (seluruh total muncul sebagai tagihan). Kini status lunasnya tetap.
-- Isi fungsi lain sama persis dengan operasional-2026-11.sql.
begin;

create or replace function public.pentol_correct_order(
  change_type text, target uuid, expected_revision integer, payload jsonb, change_reason text
) returns void language plpgsql security definer set search_path = '' as $$
declare
  o public.pentol_orders%rowtype;
  item public.pentol_order_items%rowtype;
  reason_text text := trim(change_reason);
  amount bigint;
  qty integer;
  paid_total bigint;
  order_total bigint;
  before_data jsonb;
  after_data jsonb;
  label_text text;
begin
  perform public.pentol_assert_admin();
  if change_type is null or change_type not in ('void_pay', 'unship', 'cancel_rest') then
    raise exception 'Jenis koreksi tidak dikenal.';
  end if;
  if reason_text is null or length(reason_text) not between 1 and 500 then
    raise exception 'Alasan koreksi wajib diisi, maksimal 500 karakter.';
  end if;
  select * into o from public.pentol_orders where id = target for update;
  if not found or o.cancelled then raise exception 'Pesanan aktif tidak ditemukan.'; end if;
  if o.revision is distinct from expected_revision then raise exception 'Pesanan sudah berubah. Muat ulang daftar.'; end if;
  label_text := o.customer || ' · ' || coalesce(o.excel_invoice_no, lpad(o.invoice_no::text, 5, '0'));

  if change_type = 'void_pay' then
    select p.amount into amount from public.pentol_payments p
      where p.id = (payload->>'payment_id')::uuid and p.order_id = target;
    if not found then raise exception 'Pembayaran tidak ditemukan.'; end if;
    select coalesce(sum(p.amount), 0) into paid_total from public.pentol_payments p where p.order_id = target;
    before_data := jsonb_build_object('dibayar', paid_total, 'pembayaran_dibatalkan', amount);
    delete from public.pentol_payments where id = (payload->>'payment_id')::uuid;
    after_data := jsonb_build_object('dibayar', paid_total - amount);

  elsif change_type = 'unship' then
    qty := (payload->>'quantity')::integer;
    select * into item from public.pentol_order_items
      where order_id = target and stock_id = (payload->>'stock_id')::uuid for update;
    if not found then raise exception 'Item pesanan tidak ditemukan.'; end if;
    if qty is null or qty < 1 or qty > item.shipped then
      raise exception 'Jumlah koreksi antar harus 1–% pack.', item.shipped;
    end if;
    perform 1 from public.pentol_batch_stock where id = item.stock_id for update;
    before_data := jsonb_build_object('pack_diantar', item.shipped);
    -- Item dulu, lalu stok, agar pemeriksaan stok terhubung tetap konsisten.
    update public.pentol_order_items set shipped = shipped - qty where order_id = target and stock_id = item.stock_id;
    update public.pentol_batch_stock set delivered = delivered - qty, reserved = reserved + qty, revision = revision + 1
      where id = item.stock_id;
    update public.pentol_orders set delivered = false where id = target;
    after_data := jsonb_build_object('pack_diantar', item.shipped - qty);

  else -- cancel_rest
    if not exists (select 1 from public.pentol_order_items where order_id = target and shipped > 0) then
      raise exception 'Belum ada yang diantar. Batalkan pembayaran lalu batalkan seluruh pesanan.';
    end if;
    if not exists (select 1 from public.pentol_order_items where order_id = target and shipped < quantity) then
      raise exception 'Tidak ada sisa pesanan yang belum diantar.';
    end if;
    select jsonb_agg(jsonb_build_object('stock_id', stock_id, 'pesan', quantity, 'diantar', shipped) order by stock_id)
      into before_data from public.pentol_order_items where order_id = target;
    perform 1 from public.pentol_batch_stock s where s.id in (select stock_id from public.pentol_order_items where order_id = target)
      order by s.id for update;
    for item in select * from public.pentol_order_items where order_id = target and shipped < quantity order by stock_id loop
      if item.shipped = 0 and not exists (select 1 from public.pentol_shipments where order_id = target and stock_id = item.stock_id) then
        delete from public.pentol_order_items where order_id = target and stock_id = item.stock_id;
      elsif item.shipped = 0 then
        raise exception 'Item % pernah diantar lalu dikoreksi ke 0; koreksi antar dulu sebelum membatalkan sisa.', item.stock_id;
      else
        update public.pentol_order_items set quantity = shipped where order_id = target and stock_id = item.stock_id;
      end if;
      update public.pentol_batch_stock set reserved = reserved - (item.quantity - item.shipped), revision = revision + 1
        where id = item.stock_id;
    end loop;
    update public.pentol_orders set delivered = true where id = target;
    select jsonb_agg(jsonb_build_object('stock_id', stock_id, 'pesan', quantity, 'diantar', shipped) order by stock_id)
      into after_data from public.pentol_order_items where order_id = target;
  end if;

  -- Status lunas mengikuti total baru dan pembayaran yang tersisa.
  select coalesce(sum(i.quantity::bigint * i.unit_price), 0) + o.shipping_charge into order_total
    from public.pentol_order_items i where i.order_id = target;
  select coalesce(sum(p.amount), 0) into paid_total from public.pentol_payments p where p.order_id = target;
  -- Lunas lama tanpa catatan pembayaran (paid_total = 0) tetap lunas setelah koreksi antar / batal sisa;
  -- membatalkan pembayaran terakhir tetap membuat pesanan belum lunas.
  update public.pentol_orders set
    paid = case when paid_total > 0 then paid_total >= order_total
                when change_type = 'void_pay' then false
                else o.paid end,
    revision = revision + 1
  where id = target;

  insert into public.pentol_reconciliation_history (changed_by, action, target_id, label, reason, before_value, after_value)
  values (auth.uid(), change_type, target, label_text, reason_text, before_data, after_data);
end $$;
revoke all on function public.pentol_correct_order(text, uuid, integer, jsonb, text) from public, anon, authenticated;
grant execute on function public.pentol_correct_order(text, uuid, integer, jsonb, text) to authenticated;

notify pgrst, 'reload schema';
commit;
