-- Run ONCE after 11 (safe to run again). Lets the owner and the admin delete transactions (for example test sales).
-- Requires a reason, can return the items to stock, needs the owner/admin sign-in (and the authenticator code if enforced),
-- and writes a permanent record to the Activity log (receipt, cashier, total, items, who deleted it, why).
create or replace function delete_sales(ids uuid[],restock boolean default true,reason text default null) returns integer language plpgsql security definer set search_path=public,pg_temp as $$
declare s sales;l sale_lines;n int:=0;txt text;who text;
begin
 if not is_super() then raise exception 'forbidden';end if;
 if coalesce(length(trim(reason)),0)<3 then raise exception 'A reason is required';end if;
 select coalesce(nullif(name,''),email) into who from profiles where id=auth.uid();
 for s in select * from sales where id=any(ids) for update loop
  select string_agg(sku||' x'||qty||' @'||unit_price,'; ') into txt from sale_lines where sale_id=s.id;
  if restock then
   for l in select * from sale_lines where sale_id=s.id loop
    update items set stock=stock+l.qty,status=case when status='sold_out' then 'in_stock' else status end where id=l.item_id;
   end loop;
  end if;
  delete from sale_lines where sale_id=s.id;   -- sale_costs rows are removed with them
  delete from sales where id=s.id;
  insert into audit_log(actor,actor_name,actor_role,tbl,op,ref,changes)
  values(auth.uid(),who,my_role(),'sales','DELETE',s.receipt,
   jsonb_build_object('reason',jsonb_build_array(null,left(reason,200)),'total',jsonb_build_array(s.total,null),'cashier',jsonb_build_array(s.cashier,null),
    'items',jsonb_build_array(left(txt,300),null),'returned to stock',jsonb_build_array(restock,null)));
  n:=n+1;
 end loop;
 return n;
end$$;
revoke execute on all functions in schema public from public,anon;
grant execute on function cost_batch,ship_batch,confirm_receipt,sell,my_role,is_super,current_fx,record_fx,set_discount,import_history,log_event,add_item,delete_sales to authenticated;
