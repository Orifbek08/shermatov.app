-- 13: Ҳисоботда «Касса» — ҳар кун ва филиал бўйича нақд: сотув + қарз тўлови − қайтариш − харажат − кассадан ечиш.
-- «Қарз тўловлари» — қарз қайси куни, қайси филиалга, нақд/карта бўлиб тўлангани (асл сотув билан).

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
  ),
  -- касса: Молиядаги ҳар бир кирим-чиқим (сотув, қарз тўлови, қайтариш, харажат, кассадан ечиш)
  ff as (
    select f.*, b.name as bname, b.sort as bsort, coalesce(pt.kind, '') as kind
    from fin f join branches b on b.id = f.branch_id left join pay_types pt on pt.name = f.paytype
    where f.status = 'Фаол' and f.day <@ p and (bid is null or f.branch_id = bid))
  select jsonb_build_object('ok', true, 'from', lower(p), 'to', upper(p) - 1,
    'kassa', (select coalesce(jsonb_agg(jsonb_build_object('date', to_char(day, 'YYYY-MM-DD'), 'branch', bname,
          'sale', sale, 'debt', debt, 'inOther', ino, 'ret', ret, 'exp', exp, 'wd', wd, 'outOther', outo,
          'net', sale + debt + ino - ret - exp - wd - outo, 'nonCash', nc) order by day desc, bsort, bname), '[]')
      from (select day, bname, bsort,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'in' and cat = 'Сотув'), 0) sale,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'in' and cat = 'Қарз тўлови'), 0) debt,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'in' and cat not in ('Сотув', 'Қарз тўлови')), 0) ino,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'out' and cat = 'Қайтариш'), 0) ret,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'out' and cat = 'Харажат'), 0) exp,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'out' and cat = 'Кассадан ечиш'), 0) wd,
              coalesce(sum(amount) filter (where kind = 'cash' and dir = 'out' and cat not in ('Қайтариш', 'Харажат', 'Кассадан ечиш')), 0) outo,
              coalesce(sum(case when dir = 'in' then amount else -amount end) filter (where kind <> 'cash'), 0) nc
            from ff group by day, bname, bsort) z),
    'debtPays', (select coalesce(jsonb_agg(jsonb_build_object('date', to_char(x.day, 'YYYY-MM-DD'),
          'time', to_char(x.created_at at time zone 'Asia/Tashkent', 'HH24:MI'), 'branch', x.bname, 'pay', x.paytype,
          'kind', x.kind, 'amount', x.amount, 'op', x.op_name, 'no', x.no,
          'client', coalesce(db.client, ''), 'sale', coalesce(sd0.no, ''), 'saleDate', coalesce(to_char(sd0.day, 'YYYY-MM-DD'), ''),
          'saleBranch', coalesce(sb.name, '')) order by x.day desc, x.id desc), '[]')
      from (select * from ff where cat = 'Қарз тўлови' order by day desc, id desc limit 3000) x
      left join debts db on db.id = x.debt_id left join docs sd0 on sd0.id = db.doc_id left join branches sb on sb.id = sd0.branch_id),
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
