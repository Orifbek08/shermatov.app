-- 12: Врачлар рўйхати фақат админда. Сотувчи врачни фақат рўйхатдан танлайди.
-- Ҳар бир врачнинг улуши (%) — ҳисоботда соф сотувдан ҳисобланади. Бошланғич улуш 7 %.

alter table apteka.doctors add column if not exists share numeric(5,2) not null default 7;
alter table apteka.doctors drop constraint if exists doctors_share_chk;
alter table apteka.doctors add constraint doctors_share_chk check (share >= 0 and share <= 100);
update apteka.doctors set share = 7;

-- сотувчилар ёзиб қўшган такрор номларни асл врачга бирлаштирамиз
-- аввалги номлар сақлаб қолинади (керак бўлса қайтариш учун)
create table if not exists apteka.doctor_merge_log (doc_id int primary key, old_name text not null, new_name text not null, at timestamptz not null default now());
alter table apteka.doctor_merge_log enable row level security;
insert into apteka.doctor_merge_log(doc_id, old_name, new_name)
select d.id, d.doctor, m.dst from apteka.docs d join (values
  ('dr MuharramaKurkuma', 'dr Muharrama'),
  ('Muharrama DR', 'dr Muharrama'),
  ('dr O''g''iloy opa 200', 'dr O''g''iloy opa'),
  ('dr O''g''iloy opa 200 (12:12)', 'dr O''g''iloy opa'),
  ('dr Ramazon 100 N', 'dr Ramazon'),
  ('dr Ramazon 200 N', 'dr Ramazon')) as m(src, dst) on d.doctor = m.src
on conflict do nothing;
update apteka.docs d set doctor = m.dst from (values
  ('dr MuharramaKurkuma', 'dr Muharrama'),
  ('Muharrama DR', 'dr Muharrama'),
  ('dr O''g''iloy opa 200', 'dr O''g''iloy opa'),
  ('dr O''g''iloy opa 200 (12:12)', 'dr O''g''iloy opa'),
  ('dr Ramazon 100 N', 'dr Ramazon'),
  ('dr Ramazon 200 N', 'dr Ramazon')) as m(src, dst) where d.doctor = m.src;
delete from apteka.doctors dd using (values
  ('dr MuharramaKurkuma', 'dr Muharrama'),
  ('Muharrama DR', 'dr Muharrama'),
  ('dr O''g''iloy opa 200', 'dr O''g''iloy opa'),
  ('dr O''g''iloy opa 200 (12:12)', 'dr O''g''iloy opa'),
  ('dr Ramazon 100 N', 'dr Ramazon'),
  ('dr Ramazon 200 N', 'dr Ramazon')) as m(src, dst) where dd.name = m.src;
-- рўйхатда йўқ, сотувда ишлатилмаган ном
delete from apteka.doctors dd where dd.name = 'orifbek' and not exists (select 1 from apteka.docs where doctor = dd.name);
-- фақат шу рўйхат фаол қолади
update apteka.doctors set active = name in ('dr Fayzullo', 'dr Muharrama', 'dr Mavluda', 'dr O''g''iloy opa', 'dr Ramazon',
  'dr Asilbek', 'dr Fazliddin', 'dr Gulnoza', 'dr Shermatov');

create or replace function apteka.settings_json() returns jsonb
language sql stable set search_path = apteka, pg_catalog as $$
  select jsonb_build_object('ok', true,
    'general', jsonb_build_object('name', coalesce((select value from settings where key = 'name'), ''), 'currency', coalesce((select value from settings where key = 'currency'), 'сўм')),
    'products', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'price', price, 'unit', unit, 'min', min_qty, 'note', note, 'active', active) order by sort, id) from products), '[]'),
    'branches', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'addr', addr, 'phone', phone, 'active', active) order by sort, id) from branches), '[]'),
    'doctors', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'note', note, 'share', share, 'active', active) order by name) from doctors), '[]'),
    'users', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'name', u.name, 'role', u.role, 'branch', coalesce(b.name, ''), 'phone', u.phone, 'active', u.active) order by u.role, u.name) from users u left join branches b on b.id = u.branch_id), '[]'),
    'payTypes', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'kind', kind, 'active', active) order by sort, id) from pay_types), '[]'),
    'finCats', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'grp', grp, 'name', name, 'active', active) order by grp desc, sort, id) from fin_cats), '[]'))
$$;

create or replace function apteka.do_sale(u apteka.users, req jsonb) returns jsonb
language plpgsql set search_path = apteka, pg_catalog as $$
declare r jsonb; bid int; raw jsonb; items jsonb := '[]'; d docs; x jsonb;
  client text := apteka.clean(req->>'client', 120);
  doctor text := apteka.clean(req->>'doctor', 120);
  pay text := apteka.clean(req->>'pay', 60);
  pk text; total numeric := 0; disc numeric := 0; net numeric;
  dnote text := apteka.clean(req->>'discountNote', 300);
  debt_note text := apteka.clean(req->>'debtNote', 300);
  due date; v_pays jsonb := '[]'; psum numeric := 0; debt_amt numeric := 0; pn text; pkd text; amt numeric; seen text[] := '{}'; plabel text;
begin
  r := apteka.dup(u, req); if r is not null then return r; end if;
  bid := apteka.op_branch(u, req->>'branch');
  if client = '' then perform apteka.fail('Мижоз Ф.И.Ш ни ёзинг'); end if;
  -- врач фақат админ тузган рўйхатдан; сотувчи янги врач қўша олмайди
  if doctor <> '' then
    select dd.name into doctor from doctors dd where dd.active and apteka.norm(dd.name) = apteka.norm(doctor) limit 1;
    if doctor is null then perform apteka.fail('Врачни рўйхатдан танланг. Янги врачни фақат админ қўшади'); end if;
  end if;
  if pay = '' then pay := apteka.cash_pay(); end if;  -- эски версиядаги иловалар учун
  select kind into pk from pay_types where name = pay and active;
  if pk is null then perform apteka.fail('Тўлов турини танланг'); end if;
  raw := apteka.norm_items(req->'items', true);
  for x in select value from jsonb_array_elements(raw) loop
    -- сотувда нарх ўзгармайди: ҳамма (админ ҳам) Созламалардаги нархда сотади
    if coalesce((x->>'lp')::numeric, 0) <= 0 then
      perform apteka.fail('«' || (x->>'name') || '»: нархи қўйилмаган — Созламалар → Маҳсулотларда нарх қўйинг');
    end if;
    x := x || jsonb_build_object('price', (x->>'lp')::numeric);
    x := x || jsonb_build_object('sum', (x->>'price')::numeric * (x->>'qty')::int);
    items := items || jsonb_build_array(x);
    total := total + (x->>'sum')::numeric;
  end loop;

  if coalesce(req->>'discount', '') not in ('', '0') then
    if (req->>'discount') !~ '^\d{1,14}$' then perform apteka.fail('Чегирма суммаси нотўғри'); end if;
    disc := (req->>'discount')::numeric;
  end if;
  if disc > 0 then
    if disc > total then perform apteka.fail('Чегирма сотув суммасидан (' || total || ') катта бўлмасин'); end if;
    if dnote = '' then perform apteka.fail('Чегирма сабабини ёзинг'); end if;
  else
    dnote := '';
  end if;
  net := total - disc;

  -- бўлиб тўлаш: v_pays = [{pay, amount}], йиғиндиси чек суммасига тенг
  if jsonb_typeof(req->'pays') = 'array' and jsonb_array_length(req->'pays') > 0 then
    for x in select value from jsonb_array_elements(req->'pays') loop
      pn := apteka.clean(x->>'pay', 60);
      if coalesce(x->>'amount', '') !~ '^\d{1,14}$' then perform apteka.fail('«' || pn || '»: сумма нотўғри'); end if;
      amt := (x->>'amount')::numeric;
      if amt = 0 then continue; end if;
      select kind into pkd from pay_types where name = pn and active;
      if pkd is null then perform apteka.fail('Тўлов тури топилмади: ' || pn); end if;
      if pn = any(seen) then perform apteka.fail('«' || pn || '» икки марта ёзилган'); end if;
      seen := seen || pn;
      v_pays := v_pays || jsonb_build_array(jsonb_build_object('pay', pn, 'amount', amt, 'kind', pkd));
      psum := psum + amt;
    end loop;
    if psum <> net then
      perform apteka.fail('Тўловлар йиғиндиси (' || psum || ') чек суммасига (' || net || ') тенг бўлсин');
    end if;
  elsif net > 0 then
    v_pays := jsonb_build_array(jsonb_build_object('pay', pay, 'amount', net, 'kind', pk));
  end if;
  select coalesce(sum((p->>'amount')::numeric), 0) into debt_amt from jsonb_array_elements(v_pays) p where p->>'kind' = 'debt';
  select coalesce(string_agg(p->>'pay', ' + ' order by o), pay) into plabel from jsonb_array_elements(v_pays) with ordinality t(p, o);

  if debt_amt > 0 then
    if debt_note = '' then perform apteka.fail('Қарз учун изоҳ ёзинг (масалан: телефони, қачон тўлайди)'); end if;
    if coalesce(req->>'due', '') <> '' then
      if (req->>'due') !~ '^\d{4}-\d{2}-\d{2}$' then perform apteka.fail('Тўлаш санаси нотўғри'); end if;
      due := (req->>'due')::date;
      if due < apteka.today() then perform apteka.fail('Тўлаш санаси бугундан олдин бўлмасин'); end if;
    end if;
  elsif pk = 'debt' and jsonb_array_length(v_pays) = 0 then
    perform apteka.fail('Қарзга сотиш учун сумма 0 дан катта бўлсин');
  end if;

  perform apteka.check_avail(bid, items);
  d := apteka.new_doc(u, 'Расход', bid, null, client, doctor, req, items);
  update docs set paytype = plabel, pays = case when jsonb_array_length(v_pays) > 0 then v_pays end,
                  discount = disc, discount_note = dnote where id = d.id;
  for x in select value from jsonb_array_elements(items) loop
    perform apteka.add_stock(bid, (x->>'pid')::int, -(x->>'qty')::int);
  end loop;
  if debt_amt > 0 then
    insert into debts(doc_id, branch_id, client, amount, due, note) values (d.id, bid, client, debt_amt, due, debt_note);
  end if;
  for x in select value from jsonb_array_elements(v_pays) loop
    if x->>'kind' <> 'debt' then
      perform apteka.fin_add(u, bid, 'in', 'Сотув', '', x->>'pay', (x->>'amount')::numeric, client || ' · ' || d.no, d.id, null, null);
    end if;
  end loop;
  perform apteka.bump();
  return jsonb_build_object('ok', true, 'doc', d.no, 'total', net, 'gross', total, 'discount', disc, 'debt', debt_amt > 0,
                            'debtAmount', debt_amt, 'pays', v_pays)
         || apteka.state(u);
end $$;

create or replace function apteka.report(req jsonb) returns jsonb
language plpgsql set search_path = apteka, pg_catalog as $$
declare p daterange := apteka.period(req, 400); bid int; dr text := apteka.clean(req->>'doctor', 120); res jsonb;
begin
  if apteka.clean(req->>'branch') <> '' then
    select id into bid from branches where name = apteka.clean(req->>'branch');
    if bid is null then perform apteka.fail('Филиал топилмади'); end if;
  end if;
  with r as (select * from v_rows where day <@ p and (bid is null or branch_id = bid or to_branch_id = bid)),
  a as (select * from r where status = 'Фаол'),
  s as (select * from a where type = 'Расход' and (dr = '' or doctor = dr)),
  rt as (select * from a where type = 'Қайтариш' and (dr = '' or doctor = dr)),
  sd as (
    select doc_id, min(doc) as doc, min(branch) as branch, min(branch_id) as branch_id, min(doctor) as doctor,
           min(day) as day, min(tm) as tm, min(client) as client, min(paytype) as paytype, min(op_name) as op,
           max(discount) as discount, min(discount_note) as dnote, sum(sum) as gross, (array_agg(pays))[1] as pays
    from s group by doc_id),
  bp as (
    select sd.doc_id, pp->>'pay' as pn, (pp->>'amount')::numeric as amt
    from sd cross join lateral jsonb_array_elements(coalesce(sd.pays,
      jsonb_build_array(jsonb_build_object('pay', coalesce(nullif(sd.paytype, ''), 'Кўрсатилмаган'), 'amount', sd.gross - sd.discount)))) pp),
  sr as (
    select branch, branch_id, product, doctor, day, doc_id, qty, sum, 1 as sg from s
    union all
    select branch, branch_id, product, doctor, day, doc_id, -qty, -sum, -1 from rt
    union all
    select branch, branch_id, null, doctor, day, doc_id, 0, -discount, 0 from sd where discount > 0
  )
  select jsonb_build_object('ok', true, 'from', lower(p), 'to', upper(p) - 1,
    'filter', jsonb_build_object('branch', coalesce((select name from branches where id = bid), ''), 'doctor', dr),
    'tot', jsonb_build_object(
      'gross', coalesce((select sum(sum) from s), 0),
      'discount', coalesce((select sum(discount) from sd), 0),
      'discDocs', (select count(*) from sd where discount > 0),
      'retSum', coalesce((select sum(sum) from rt), 0),
      'sum', coalesce((select sum(sum) from sr), 0),
      'qty', coalesce((select sum(qty) from sr), 0),
      'soldQty', coalesce((select sum(qty) from s), 0),
      'retQty', coalesce((select sum(qty) from rt), 0),
      'docs', (select count(*) from sd),
      'retDocs', (select count(distinct doc_id) from rt),
      'clients', (select count(distinct apteka.norm(client)) from sd),
      'inQty', coalesce((select sum(qty) from a where type = 'Приход'), 0),
      'trQty', coalesce((select sum(qty) from a where type = 'Ўтказма'), 0),
      'cancelled', (select count(distinct doc_id) from r where status = 'Бекор')),
    'byBranch', (select coalesce(jsonb_object_agg(b.name, jsonb_build_object(
        'sum', coalesce(x.sm, 0), 'qty', coalesce(x.q, 0), 'docs', coalesce(x.dc, 0),
        'gross', coalesce(g.sm, 0), 'disc', coalesce(g.ds, 0), 'retSum', coalesce(rr.sm, 0), 'retQty', coalesce(rr.q, 0),
        'inQty', coalesce(i.q, 0), 'trIn', coalesce(ti.q, 0), 'trOut', coalesce(tou.q, 0))), '{}')
      from branches b
      left join (select branch_id, sum(sum) sm, sum(qty) q, count(distinct doc_id) filter (where sg > 0) dc from sr group by 1) x on x.branch_id = b.id
      left join (select branch_id, sum(gross) sm, sum(discount) ds from sd group by 1) g on g.branch_id = b.id
      left join (select branch_id, sum(sum) sm, sum(qty) q from rt group by 1) rr on rr.branch_id = b.id
      left join (select branch_id, sum(qty) q from a where type = 'Приход' group by 1) i on i.branch_id = b.id
      left join (select to_branch_id bid2, sum(qty) q from a where type = 'Ўтказма' and coalesce(tr_state, 'accepted') = 'accepted' group by 1) ti on ti.bid2 = b.id
      left join (select branch_id, sum(qty) q from a where type = 'Ўтказма' group by 1) tou on tou.branch_id = b.id
      where (bid is null or b.id = bid)
        and (b.active or x.branch_id is not null or i.branch_id is not null or ti.bid2 is not null or tou.branch_id is not null)),
    'byProduct', (select coalesce(jsonb_object_agg(product, jsonb_build_object('qty', q, 'sum', sm, 'ret', rq)), '{}')
      from (select product, sum(qty) q, sum(sum) sm, sum(case when sg < 0 then -qty else 0 end) rq from sr where product is not null group by 1) z),
    'byDoctor', (select coalesce(jsonb_object_agg(dn, jsonb_build_object('sum', sm, 'qty', q, 'docs', dc,
          'share', sh, 'fee', case when sh is null then 0 else round(sm * sh / 100) end)), '{}')
      from (select coalesce(nullif(z0.doctor, ''), '— (врачсиз)') dn, sum(z0.sum) sm, sum(z0.qty) q,
                   count(distinct z0.doc_id) filter (where z0.sg > 0) dc,
                   (select dd.share from doctors dd where dd.name = z0.doctor) sh
            from sr z0 group by z0.doctor) z),
    'byDay', (select coalesce(jsonb_object_agg(to_char(day, 'YYYY-MM-DD'), jsonb_build_object('sum', sm, 'docs', dc, 'qty', q)), '{}')
      from (select day, sum(sum) sm, count(distinct doc_id) filter (where sg > 0) dc, sum(qty) q from sr group by 1) z),
    'matrix', (select coalesce(jsonb_object_agg(product, m), '{}')
      from (select product, jsonb_object_agg(branch, q) m from (select product, branch, sum(qty) q from sr where product is not null group by 1, 2) y group by 1) z),
    'byPay', (select coalesce(jsonb_agg(jsonb_build_object('pay', pn, 'sum', sm, 'docs', dc) order by sm desc), '[]')
      from (select pn, sum(amt) sm, count(distinct doc_id) dc from bp group by 1) z),
    'discounts', (select coalesce(jsonb_agg(jsonb_build_object('doc', doc, 'date', to_char(day, 'YYYY-MM-DD'), 'time', tm,
          'branch', branch, 'client', client, 'op', op, 'gross', gross, 'disc', discount, 'note', dnote) order by day desc, doc_id desc), '[]')
      from (select * from sd where discount > 0 order by day desc, doc_id desc limit 1000) z),
    'debt', jsonb_build_object(
      'open', coalesce((select sum(left_amt) from v_debts where doc_status = 'Фаол' and left_amt > 0 and (bid is null or branch_id = bid)), 0),
      'openCount', (select count(*) from v_debts where doc_status = 'Фаол' and left_amt > 0 and (bid is null or branch_id = bid)),
      'given', coalesce((select sum(amount) from v_debts where doc_status = 'Фаол' and day <@ p and (bid is null or branch_id = bid)
                         and (dr = '' or doctor = dr)), 0),
      'paid', coalesce((select sum(amount) from fin where status = 'Фаол' and cat = 'Қарз тўлови' and day <@ p
                        and (bid is null or branch_id = bid)), 0)))
  into res;
  return res;
end $$;

create or replace function apteka.handle(req jsonb) returns jsonb
language plpgsql set search_path = apteka, pg_catalog as $$
declare a text := coalesce(req->>'action', ''); u users; v bigint; h text; res jsonb; old_dr text; new_dr text; v_share numeric;
begin
  if a = 'login' then return apteka.login(req); end if;
  if a = 'ping' then return jsonb_build_object('ok', true, 'v', 'supabase-7'); end if;
  if a = 'export' then return apteka.export(req); end if;

  select uu.* into u from sessions s join users uu on uu.id = s.user_id
  where s.token = coalesce(req->>'t', '') and s.expires_at > now() and uu.active;
  if u.id is null or (u.role <> 'admin' and not exists (select 1 from branches where id = u.branch_id and active)) then
    return jsonb_build_object('ok', false, 'auth', true, 'error', 'Сеанс тугади — қайта киринг');
  end if;

  if a = 'boot' then
    return jsonb_build_object('ok', true, 'user', apteka.pub_user(u), 'cfg', apteka.cfg()) || apteka.state(u);
  elsif a = 'sync' then
    v := (select ver from meta where id = 1);
    h := md5(apteka.cfg()::text);
    res := jsonb_build_object('ok', true, 'ver', v, 'cfgHash', h);
    if coalesce(req->>'cfgHash', '') <> h then res := res || jsonb_build_object('cfg', apteka.cfg()); end if;
    if coalesce(req->>'ver', '') = v::text and coalesce(req->>'cfgHash', '') = h then
      return res || '{"same": true}';
    end if;
    return res || jsonb_build_object('stock', apteka.stock_json(u), 'today', apteka.today_rows(u), 'pending', apteka.pending_json(u));
  elsif a = 'sale' then return apteka.do_sale(u, req);
  elsif a = 'income' then return apteka.do_income(u, req);
  elsif a = 'transfer' then return apteka.do_transfer(u, req);
  elsif a = 'trAccept' then return apteka.tr_accept(u, req);
  elsif a = 'trReject' then return apteka.tr_reject(u, req);
  elsif a = 'return' then return apteka.do_return(u, req);
  elsif a = 'cancel' then return apteka.do_cancel(u, req);
  elsif a = 'history' then return apteka.history(u, req);
  elsif a = 'clients' then return apteka.clients(req);
  elsif a = 'saleLookup' then return apteka.sale_lookup(u, req);
  elsif a = 'debts' then return apteka.debts_list(u, req);
  elsif a = 'debtPay' then return apteka.debt_pay(u, req);
  elsif a = 'debtEdit' then return apteka.debt_edit(u, req);
  elsif a = 'finAdd' then return apteka.fin_manual(u, req);
  elsif a = 'finCancel' then return apteka.fin_cancel(u, req);
  elsif a = 'finance' then return apteka.finance(u, req);
  end if;

  if u.role <> 'admin' then perform apteka.fail('Фақат админ учун'); end if;
  if a = 'report' then return apteka.report(req);
  elsif a = 'exportRows' then return apteka.export_rows(req);
  elsif a = 'settings' then return apteka.settings_json();
  elsif a = 'save' then
    if req->>'kind' in ('paytype', 'fincat') then return apteka.save_fin_settings(u, req); end if;
    if req->>'kind' = 'doctor' then
      select name into old_dr from doctors where id = nullif(req->'item'->>'id', '')::int;
      v_share := coalesce(nullif(replace(req->'item'->>'share', ',', '.'), '')::numeric, 7);
      if v_share < 0 or v_share > 100 then perform apteka.fail('Улуш 0 дан 100 % гача бўлади'); end if;
    end if;
    res := apteka.save_settings(u, req);
    if req->>'kind' = 'doctor' then
      new_dr := apteka.clean(req->'item'->>'name', 120);
      update doctors set share = v_share where lower(name) = lower(new_dr);
      -- врач номи ўзгарса, эски сотувлар ҳам янги номга ўтади (ҳисобот бўлинмасин)
      if old_dr is not null and old_dr <> new_dr then update docs set doctor = new_dr where doctor = old_dr; perform apteka.bump(); end if;
      res := apteka.settings_json();
    end if;
    if req->>'kind' = 'user' then
      -- кассир телефони (чекда чиқади)
      update users set phone = apteka.clean(req->'item'->>'phone', 40)
      where lower(name) = lower(apteka.clean(req->'item'->>'name', 150));
      res := apteka.settings_json();
    end if;
    return res;
  end if;
  perform apteka.fail('Номаълум амал: ' || a);
  return null;
end $$;

select apteka.bump();
