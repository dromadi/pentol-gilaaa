// Uji katalog pembeli (index.html + catalog.js) dengan Supabase tiruan.
import { test, assert, equal } from './harness.js';
import { SUPABASE } from './mock.js';

const base = [['UR',36000,1,null],['PK',39000,0,null],['TP',29000,1,null],['JM',36000,1,2],['MZ',36000,0,null],
  ['RJ',36000,1,null],['TD',35000,1,null],['PG',41000,1,null],['SG',15000,1,null]];
const catalog = (patch = {}) => base.map(([sku, price, available, max_qty]) => ({ sku, price, available, max_qty, ...(patch[sku] || {}) }));

export function catalogTests(browser, devices, baseUrl) {
  async function open(handler) {
    const context = await browser.newContext(devices['Pixel 7']);
    const page = await context.newPage();
    const problems = [];
    page.on('pageerror', error => problems.push(error.message));
    page.on('console', message => { if (/Content.Security/i.test(message.text())) problems.push(message.text()); });
    await page.route('https://fonts.googleapis.com/**', r => r.fulfill({ status: 200, contentType: 'text/css', body: '' }));
    await page.route(SUPABASE + '/**', route => handler(route, route.request().url().split('/rpc/')[1]));
    await page.goto(baseUrl + '/');
    await page.waitForTimeout(400);
    return { page, problems, close: () => context.close() };
  }
  const json = (route, body, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
  const card = (page, id) => page.locator(`[data-product="${id}"]`);

  test('stok tipis: jumlah sisa tidak ditampilkan, tombol + berhenti di batas dengan keterangan', async () => {
    const s = await open(route => json(route, catalog()));
    await card(s.page, 'JM').locator('[data-add]').click();
    await card(s.page, 'JM').locator('[data-menu-change="1"]').click();
    assert(!(await card(s.page, 'JM').textContent()).includes('Sisa'), 'jumlah sisa tidak tampil');
    assert(!(await s.page.textContent('#products')).match(/\d+ pack(?! ·| \/)/), 'tidak ada angka stok di katalog');
    equal(await card(s.page, 'JM').locator('[data-max-note]').textContent(), 'Jumlah maksimal tercapai', 'keterangan batas');
    assert(await card(s.page, 'JM').locator('[data-max-note]').isVisible(), 'keterangan tampil saat batas');
    assert(await card(s.page, 'JM').locator('[data-menu-change="1"]').isDisabled(), 'tombol + mati di batas');
    equal(s.problems, [], 'tanpa error / pelanggaran CSP');
    await s.close();
  });

  test('gagal memuat stok: banner dan tombol Coba lagi', async () => {
    let fail = true;
    const s = await open(route => fail ? route.abort() : json(route, catalog()));
    assert(await s.page.isVisible('#stock-status'), 'banner tampil');
    fail = false;
    await s.page.click('#stock-retry');
    await s.page.waitForTimeout(300);
    assert(await s.page.isHidden('#stock-status'), 'banner hilang setelah berhasil');
    await s.close();
  });

  test('server menolak karena stok: keranjang diturunkan', async () => {
    const s = await open((route, fn) => fn === 'pentol_submit_checkout'
      ? json(route, { code: 'P0001', hint: 'stock', message: 'Stok Pentol Urat tersisa 3 pack.', details: null }, 400)
      : json(route, catalog()));
    await card(s.page, 'UR').locator('[data-add]').click();
    for (let i = 0; i < 4; i++) await card(s.page, 'UR').locator('[data-menu-change="1"]').click();
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Budi');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.click('#whatsapp');
    await s.page.waitForTimeout(500);
    equal(await s.page.locator('#cart-items .qty span').first().textContent(), '3', 'jumlah disesuaikan');
    const message = await s.page.textContent('#feedback');
    assert(message.startsWith('Stok Pentol Urat tidak cukup') && !message.includes('3 pack'), 'pesan stok tanpa angka sisa: ' + message);
    await s.close();
  });

  test('varian habis di bawah; Diantar mewajibkan alamat; data pembeli diingat', async () => {
    const s = await open((route, fn) => fn === 'pentol_submit_checkout' ? route.fulfill({ status: 204 }) : json(route, catalog()));
    const order = await s.page.$$eval('[data-product]', cards => cards.map(card => card.dataset.product));
    equal(order.slice(-2), ['PK', 'MZ'], 'varian habis di urutan terakhir');
    await card(s.page, 'UR').locator('[data-add]').click();
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Budi');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.locator('.method-choice span', { hasText: 'Diantar' }).click();
    assert(await s.page.$eval('[name=location]', input => input.required), 'alamat wajib saat Diantar');
    await s.page.fill('[name=location]', 'Gedung B');
    await s.page.click('#whatsapp');
    await s.page.waitForTimeout(400);
    await s.page.reload();
    await s.page.waitForTimeout(400);
    await card(s.page, 'TP').locator('[data-add]').click();
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    const values = await s.page.evaluate(() => { const e = document.getElementById('order-form').elements;
      return [e.buyer.value, e.phone.value, e.location.value, e.method.value]; });
    equal(values, ['Budi', '081234567890', 'Gedung B', 'Diantar'], 'data pembeli terisi otomatis');
    await s.close();
  });

  test('jadwal terima ikut terkirim; layar selesai menggantikan keranjang kosong', async () => {
    let sent;
    const s = await open((route, fn) => {
      if (fn === 'pentol_submit_checkout') { sent = route.request().postDataJSON(); return route.fulfill({ status: 204 }); }
      return json(route, catalog());
    });
    const tomorrow = await s.page.evaluate(() => {
      const t = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Jakarta' }).format(new Date());
      return new Date(Date.parse(t + 'T00:00:00Z') + 864e5).toISOString().slice(0, 10);
    });
    await card(s.page, 'UR').locator('[data-add]').click();
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Sari');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.locator('.method-choice span', { hasText: 'Diantar' }).click();
    equal(await s.page.textContent('#when-legend'), 'Mau diantar kapan?', 'judul jadwal ikut cara terima');
    await s.page.locator('.when-choice span', { hasText: 'Besok' }).click();
    await s.page.fill('[name=location]', 'Gedung C');
    await s.page.fill('[name=notes]', 'titip satpam');
    await s.page.click('#whatsapp');
    await s.page.waitForSelector('#checkout-receipt:not([hidden])');
    equal(sent.customer_note, 'Diantar · Jadwal: ' + tomorrow + ' · titip satpam', 'catatan berisi jadwal');
    assert(await s.page.isHidden('#summary-panel') && await s.page.isHidden('.checkout-progress'), 'keranjang kosong tidak tampil');
    equal(await s.page.textContent('#receipt-title'), 'Pesananmu sudah masuk', 'judul berhasil');
    assert((await s.page.textContent('#receipt-items')).includes('Pentol Urat × 1 pack'), 'rincian pesanan');
    assert((await s.page.textContent('#receipt-status')).includes(sent.request_id.slice(0, 8)), 'kode pendek sama dengan admin');
    assert(decodeURIComponent(await s.page.getAttribute('#receipt-whatsapp', 'href')).includes('Jadwal: '), 'pesan WA memuat jadwal');
    await s.page.click('#receipt-done');
    assert(!await s.page.evaluate(() => document.getElementById('cart').open), 'Selesai menutup keranjang');
    await s.page.click('[data-cart] >> nth=0');
    assert(await s.page.isVisible('#summary-panel') && await s.page.isHidden('#checkout-receipt'), 'buka lagi = keranjang baru');
    equal(s.problems, [], 'tanpa error / pelanggaran CSP');
    await s.close();
  });

  test('pre-order: stok kosong tapi ada PO bisa dipesan, dengan perkiraan tiba', async () => {
    let sent;
    const s = await open((route, fn) => {
      if (fn === 'pentol_submit_checkout') { sent = route.request().postDataJSON(); return route.fulfill({ status: 204 }); }
      return json(route, catalog({ PK: { available: 1, max_qty: 4, preorder: true, eta: '2026-11-27' } }));
    });
    const pk = card(s.page, 'PK');
    equal(await pk.locator('.sold').textContent(), 'PRE-ORDER', 'lencana pre-order, bukan SOLD OUT');
    assert((await pk.textContent()).includes('dikirim setelah stok datang, perkiraan Jum, 27 Nov'), 'keterangan & perkiraan: ' + await pk.textContent());
    assert(!(await pk.textContent()).includes('Stok habis'), 'tidak tertulis habis');
    equal(await card(s.page, 'MZ').locator('.sold').textContent(), 'SOLD OUT', 'tanpa PO tetap habis');
    await pk.locator('[data-add]').click();
    await s.page.click('#dock [data-cart]');
    assert((await s.page.textContent('#cart-items')).includes('pre-order'), 'keranjang menandai pre-order');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Dewi');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.click('#whatsapp');
    await s.page.waitForSelector('#checkout-receipt:not([hidden])');
    equal(sent.cart, [{ sku: 'PK', quantity: 1 }], 'terkirim ke toko');
    assert((await s.page.textContent('#receipt-items')).includes('Pentol Kecil × 1 pack (pre-order, perkiraan stok datang Jum, 27 Nov)'), 'rincian memuat pre-order');
    equal(s.problems, [], 'tanpa error / pelanggaran CSP');
    await s.close();
  });

  test('varian dari database: varian baru tampil, yang tidak dijual hilang, tab Lainnya muncul', async () => {
    const rows = [['UR','Pentol Urat','9 pcs / pack','Pentol',36000],['TP','Tahu Pentol','30 pcs / pack','Tahu',29000],
      ['BK','Bakso Kuah','10 pcs / pack','Lainnya',40000]].map(([sku, name, size, category, price]) =>
      ({ sku, name, size, category, price, available: 1, max_qty: null, preorder: false, eta: null }));
    const s = await open((route, fn) => fn === 'pentol_catalog_v4' ? json(route, rows) : json(route, catalog()));
    const ids = await s.page.$$eval('[data-product]', cards => cards.map(card => card.dataset.product));
    equal(ids, ['UR', 'TP', 'BK'], 'hanya varian yang dijual, urut dari database');
    assert((await card(s.page, 'BK').textContent()).includes('10 pcs / pack'), 'ukuran dari database');
    assert(await s.page.isVisible('[data-filter="Lainnya"]'), 'tab Lainnya muncul');
    await s.page.click('[data-filter="Lainnya"]');
    equal(await s.page.$$eval('[data-product]', cards => cards.map(card => card.dataset.product)), ['BK'], 'filter Lainnya');
    equal(s.problems, [], 'tanpa error / pelanggaran CSP');
    await s.close();
  });

  test('varian disembunyikan saat pembeli checkout: ditolak, keluar dari keranjang, pesan jelas', async () => {
    const row = (sku, name) => ({ sku, name, size: '9 pcs / pack', category: 'Pentol', price: 36000, available: 1, max_qty: null, preorder: false, eta: null });
    let hidden = false;
    const s = await open((route, fn) => {
      if (fn === 'pentol_submit_checkout') hidden = true;
      if (fn === 'pentol_submit_checkout') return json(route, { code: 'P0001', hint: 'stock', message: 'Varian Pentol Jamur tidak dijual lagi.', details: null }, 400);
      if (fn === 'pentol_catalog_v4') return json(route, hidden ? [row('UR', 'Pentol Urat')] : [row('UR', 'Pentol Urat'), row('JM', 'Pentol Jamur')]);
      return json(route, catalog());
    });
    await card(s.page, 'UR').locator('[data-add]').click();
    await card(s.page, 'JM').locator('[data-add]').click();
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Budi');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.click('#whatsapp');
    await s.page.waitForTimeout(500);
    const message = await s.page.textContent('#feedback');
    assert(message.startsWith('Varian Pentol Jamur tidak dijual lagi.'), 'pesan jelas: ' + message);
    assert(!(await s.page.textContent('#cart-items')).includes('Jamur'), 'keluar dari keranjang');
    assert((await s.page.textContent('#cart-items')).includes('Urat'), 'varian lain tetap');
    await s.close();
  });

  test('nama varian dari database aman di HTML; stok ditolak menyesuaikan varian yang namanya persis', async () => {
    const row = (sku, name) => ({ sku, name, size: '9 pcs <i>/</i> pack', category: 'Tahu', price: 30000, available: 1, max_qty: null, preorder: false, eta: null });
    const s = await open((route, fn) => {
      if (fn === 'pentol_submit_checkout') return json(route, { code: 'P0001', hint: 'stock', message: 'Stok Tahu Pedas tersisa 1 pack.', details: null }, 400);
      if (fn === 'pentol_catalog_v4') return json(route, [row('TH', 'Tahu'), row('TPD', 'Tahu Pedas'), row('SP', 'Pentol "Super" <b>X</b>')]);
      return json(route, catalog());
    });
    equal(await card(s.page, 'SP').locator('h3').textContent(), 'Pentol "Super" <b>X</b>', 'nama tampil apa adanya');
    equal(await s.page.locator('#products b, #products i').count(), 0, 'tidak menjadi HTML');
    equal(await card(s.page, 'SP').locator('[data-add]').getAttribute('aria-label'), 'Tambah Pentol "Super" <b>X</b>', 'atribut utuh');
    for (const id of ['TH', 'TPD']) {
      await card(s.page, id).locator('[data-add]').click();
      for (let i = 0; i < 2; i++) await card(s.page, id).locator('[data-menu-change="1"]').click();
    }
    await s.page.click('#dock [data-cart]');
    await s.page.click('#continue-checkout');
    await s.page.fill('[name=buyer]', 'Budi');
    await s.page.fill('[name=phone]', '081234567890');
    await s.page.click('#whatsapp');
    await s.page.waitForTimeout(500);
    const rows = await s.page.$$eval('#cart-items .cart-row', xs => xs.map(x => x.querySelector('strong').textContent + '=' + x.querySelector('.qty span').textContent));
    equal(rows.sort(), ['Tahu Pedas=1', 'Tahu=3'], 'yang dikurangi Tahu Pedas, bukan Tahu');
    equal(s.problems, [], 'tanpa error');
    await s.close();
  });

  test('CSP katalog memblokir skrip sisipan', async () => {
    const s = await open(route => json(route, catalog()));
    const ran = await s.page.evaluate(() => new Promise(resolve => {
      window.injected = 0;
      const script = document.createElement('script');
      script.textContent = 'window.injected = 1';
      document.head.append(script);
      setTimeout(() => resolve(window.injected), 200);
    }));
    equal(ran, 0, 'skrip sisipan tidak jalan');
    await s.close();
  });
}
