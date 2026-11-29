-- 11: Сотувчи фақат ўз филиали қолдиғини кўради. Админ — ҳаммасини.
-- Бошқа филиаллар қолдиғи сотувчига серверданоқ юборилмайди.

create or replace function apteka.stock_json(u apteka.users) returns jsonb
language sql stable set search_path = apteka, pg_catalog as $$
  select coalesce(jsonb_object_agg(b.name, x.obj), '{}')
  from branches b
  cross join lateral (
    select coalesce(jsonb_object_agg(p.name, coalesce(s.qty, 0)), '{}') as obj
    from products p left join stock s on s.branch_id = b.id and s.product_id = p.id
    where p.active
  ) x
  where b.active and (u.role = 'admin' or b.id = u.branch_id)
$$;

create or replace function apteka.state(u apteka.users) returns jsonb
language sql stable set search_path = apteka, pg_catalog as $$
  select jsonb_build_object('ver', (select ver from meta where id = 1), 'cfgHash', md5(apteka.cfg()::text),
    'stock', apteka.stock_json(u), 'today', apteka.today_rows(u), 'pending', apteka.pending_json(u))
$$;

create or replace function apteka.handle(req jsonb) returns jsonb
language plpgsql set search_path = apteka, pg_catalog as $$
declare a text := coalesce(req->>'action', ''); u users; v bigint; h text; res jsonb;
begin
  if a = 'login' then return apteka.login(req); end if;
  if a = 'ping' then return jsonb_build_object('ok', true, 'v', 'supabase-6'); end if;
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
    res := apteka.save_settings(u, req);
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


-- эски кешдаги бошқа филиаллар қолдиғи янгилансин
select apteka.bump();
