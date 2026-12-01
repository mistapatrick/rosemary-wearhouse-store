-- Run ONCE after 10 (safe to run again). Makes repeated requests harmless:
--  * a double-clicked or retried SALE is recorded once
--  * a double-clicked or retried NEW ITEM is created once, and item + cost are saved together
--  * shipping or discounting twice does nothing the second time
--  * two batches cannot share a name and ship date
alter table sales add column if not exists request_id uuid;
alter table items add column if not exists request_id uuid;
create unique index if not exists sales_request_id on sales(request_id);
create unique index if not exists items_request_id on items(request_id);
do $$ begin
 create unique index if not exists batches_name_date on batches(lower(name),ship_date);
exception when unique_violation then
 raise notice 'Two batches already share a name and ship date, so the uniqueness rule was skipped. Rename one, then run this file again.';
end $$;

-- POS checkout with an idempotency key (req). Same key = same receipt, never a second sale.
drop function if exists sell(text,text,jsonb);
create or replace function sell(cust text,pay text,lines jsonb,req uuid default null) returns text language plpgsql security definer set search_path=public,pg_temp as $$
declare s uuid;rc text;l jsonb;it items;lid uuid;t numeric:=0;eff numeric;pr numeric;q int;rl text:=my_role();
begin
 if rl is null then raise exception 'forbidden';end if;
 if req is not null then
  select receipt into rc from sales where request_id=req;
  if found then return rc;end if;
 end if;
 rc:='RWH-'||lpad(nextval('receipt_seq')::text,4,'0');
 insert into sales(receipt,customer,payment,sold_by,fx,cashier,request_id)
  values(rc,nullif(cust,''),pay,auth.uid(),current_fx(),(select coalesce(nullif(name,''),email) from profiles where id=auth.uid()),req)
  on conflict(request_id) do nothing returning id into s;
 if s is null then return (select receipt from sales where request_id=req);end if;
 for l in select * from jsonb_array_elements(lines) loop
  q:=(l->>'qty')::int;pr:=(l->>'price')::numeric;
  select * into it from items where id=(l->>'item_id')::uuid and status='in_stock' for update;
  if not found or q<1 or it.stock<q or pr<0 then raise exception 'Not enough stock or bad price for %',coalesce(it.sku,'item');end if;
  eff:=case when it.price_ngn is null then null else round(it.price_ngn*(1-it.discount_pct/100)) end;
  if rl='staff' and (eff is null or pr<eff) then raise exception 'Price is below the authorised price for %',it.sku;end if;
  update items set stock=stock-q,status=case when stock-q=0 then 'sold_out' else status end where id=it.id;
  insert into sale_lines(sale_id,item_id,sku,name,qty,unit_price,list_price,disc_pct,auth_by)
   values(s,it.id,it.sku,it.name,q,pr,it.price_ngn,it.discount_pct,it.discount_by) returning id into lid;
  insert into sale_costs select lid,landed_ngn from item_costs where item_id=it.id;
  t:=t+q*pr;
 end loop;
 update sales set total=t where id=s;return rc;end$$;

-- Add an item AND its costs in one step (all or nothing), once per request id.
create or replace function add_item(p jsonb) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare rl text:=my_role();rid uuid:=nullif(p->>'request_id','')::uuid;iid uuid;sk text;q int:=(p->>'qty')::int;
begin
 if rl is null then raise exception 'forbidden';end if;
 if q is null or q<1 then raise exception 'Quantity must be at least 1';end if;
 if rid is not null then
  select id,items.sku into iid,sk from items where request_id=rid;
  if found then return jsonb_build_object('id',iid,'sku',sk,'duplicate',true);end if;
 end if;
 begin
  if rl='staff' then
   if nullif(p->>'price_ngn','') is null then raise exception 'A selling price is required';end if;
   insert into items(name,category,gender,colour,brand,size,condition,qty,price_ngn,source,status,stock,qty_received,request_id)
   values(p->>'name',p->>'category',p->>'gender',p->>'colour',nullif(p->>'brand',''),nullif(p->>'size',''),nullif(p->>'condition',''),q,(p->>'price_ngn')::numeric,'local','in_stock',q,q,rid)
   returning id,items.sku into iid,sk;
   insert into item_costs(item_id,other_ng,landed_ngn,entry_cur,entry_amt)
   values(iid,coalesce((p->>'other_ng')::numeric,0),coalesce((p->>'other_ng')::numeric,0),'NGN',coalesce((p->>'other_ng')::numeric,0));
  elsif is_super() then
   insert into items(batch_id,name,category,gender,colour,brand,size,condition,qty,price_usd,request_id)
   values((p->>'batch_id')::uuid,p->>'name',p->>'category',p->>'gender',p->>'colour',nullif(p->>'brand',''),nullif(p->>'size',''),nullif(p->>'condition',''),q,nullif(p->>'price_usd','')::numeric,rid)
   returning id,items.sku into iid,sk;
   insert into item_costs(item_id,cost_usd,other_usd,entry_cur,entry_amt)
   values(iid,coalesce((p->>'cost_usd')::numeric,0),coalesce((p->>'other_usd')::numeric,0),'USD',coalesce((p->>'cost_usd')::numeric,0));
  else raise exception 'forbidden';end if;
 exception when unique_violation then
  if rid is not null then
   select id,items.sku into iid,sk from items where request_id=rid;
   if found then return jsonb_build_object('id',iid,'sku',sk,'duplicate',true);end if;
  end if;
  raise;
 end;
 return jsonb_build_object('id',iid,'sku',sk,'duplicate',false);
end$$;

-- Shipping a batch twice is a harmless no-op (it used to raise an error after a lost response).
create or replace function ship_batch(b uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare f numeric;
begin
 if not is_super() then raise exception 'forbidden';end if;
 if exists(select 1 from batches where id=b and status='shipped') then return;end if;
 select fx into f from batches where id=b;
 update item_costs c set landed_ngn=r.landed,hold_ngn=r.hold from cost_batch(b) r where c.item_id=r.item_id;
 update items i set price_usd=coalesce(i.price_usd,round(r.suggested/f,2)),status='in_transit' from cost_batch(b) r where i.id=r.item_id;
 update batches set status='shipped' where id=b;
end$$;

-- Setting the same discount again changes nothing (and does not overwrite who authorised it).
create or replace function set_discount(i uuid,pct numeric,note text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if not is_super() then raise exception 'forbidden';end if;
 if pct<0 or pct>90 then raise exception 'Discount must be between 0 and 90 percent';end if;
 if not exists(select 1 from items where id=i and status='in_stock') then raise exception 'Only in-stock items can be discounted';end if;
 update items set discount_pct=pct,discount_by=case when pct>0 then auth.uid() end,discount_at=case when pct>0 then now() end,discount_note=case when pct>0 then note end
 where id=i and status='in_stock' and (discount_pct is distinct from pct or (pct>0 and discount_note is distinct from note));
end$$;

revoke execute on all functions in schema public from public,anon;
grant execute on function cost_batch,ship_batch,confirm_receipt,sell,my_role,is_super,current_fx,record_fx,set_discount,import_history,log_event,add_item to authenticated;
