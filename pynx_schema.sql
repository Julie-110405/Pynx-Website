


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."can_view_marketing"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.current_department() in ('marketing', 'admin', 'inventory', 'procurement'), false);
$$;


ALTER FUNCTION "public"."can_view_marketing"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_department"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select lower(p.department) from public.profiles p where p.id = auth.uid();
$$;


ALTER FUNCTION "public"."current_department"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_can_view_purchasing"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.inv_department() in ('inventory', 'admin', 'procurement'), false);
$$;


ALTER FUNCTION "public"."inv_can_view_purchasing"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_department"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select lower(p.department) from public.profiles p where p.id = auth.uid();
$$;


ALTER FUNCTION "public"."inv_department"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_is_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.inv_department() = 'admin', false);
$$;


ALTER FUNCTION "public"."inv_is_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_link_purchase_order"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_ipr bigint;
begin
  select inventory_request_id into v_ipr from public.purchase_requests where id = new.purchase_request_id;
  if v_ipr is not null then
    update public.inventory_purchase_requests
       set status = 'Ordered', ordered_at = coalesce(ordered_at, now()), po_code = new.code
     where id = v_ipr and status in ('With Purchasing', 'Ordered');
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."inv_link_purchase_order"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_pr_after_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if new.design_id is not null and new.status is distinct from old.status
     and to_regclass('public.purchasing_requests') is not null then
    begin
      if new.status in ('Ordered', 'Delivered') then
        update public.purchasing_requests set status = 'Purchased', in_inventory = false
         where design_id = new.design_id and lower(product_name) = lower(new.item_name) and status = 'Requested';
      elsif new.status = 'Stocked' then
        update public.purchasing_requests set status = 'Purchased', in_inventory = true
         where design_id = new.design_id and lower(product_name) = lower(new.item_name)
           and (status = 'Requested' or not in_inventory);
      end if;
    exception when others then null;
    end;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."inv_pr_after_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_pr_finance_rejected"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
 IF NEW.inventory_request_id IS NOT NULL THEN UPDATE public.inventory_purchase_requests SET notes=trim(coalesce(notes,'')||' · Finance rejected: '||coalesce(NEW.finance_remarks,'')) WHERE id=NEW.inventory_request_id; END IF;
 RETURN NEW;
END; $$;


ALTER FUNCTION "public"."inv_pr_finance_rejected"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inv_sync_delivery"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_ipr bigint;
begin
  select pr.inventory_request_id into v_ipr
    from public.purchase_orders po
    join public.purchase_requests pr on pr.id = po.purchase_request_id
   where po.id = new.purchase_order_id;

  if v_ipr is not null then
    if tg_op = 'INSERT' then
      update public.inventory_purchase_requests
         set delivery_code = new.code, expected_date = new.expected_date
       where id = v_ipr;
    elsif new.status in ('Received', 'Completed', 'With Issues') then
      update public.inventory_purchase_requests
         set delivery_code = new.code,
             expected_date = coalesce(new.expected_date, expected_date),
             status        = case when status in ('With Purchasing', 'Ordered') then 'Delivered' else status end,
             delivered_qty = coalesce(new.actual_received_qty, new.qty, delivered_qty),
             delivered_at  = coalesce(delivered_at, now())
       where id = v_ipr and status in ('With Purchasing', 'Ordered', 'Delivered');
    end if;
  end if;

  -- OLD only exists on UPDATE, so it is checked in its own block
  if tg_op = 'UPDATE' then
    if new.status = 'Completed' and old.status is distinct from 'Completed' then
      begin
        perform public.inventory_stock_in_delivery(new.id::text, null);
      exception when others then
        raise warning 'Delivery % could not be added to Inventory automatically: %', new.code, sqlerrm;
      end;
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."inv_sync_delivery"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_accept_requisition"("p_req" "text", "p_request_key" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  r record; it record; v_left numeric; v_have numeric; v_n int := 0;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;

  select id, status into r from public.marketing_requisitions where id = p_req for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if r.status not in ('Approved', 'Partial') then raise exception 'This requisition is not open.'; end if;

  insert into public.inventory_release_keys (request_key, requisition_id)
  values (coalesce(nullif(p_request_key, ''), gen_random_uuid()::text), p_req)
  on conflict do nothing;
  if not found then return jsonb_build_object('duplicate', true); end if;

  for it in
    select * from public.marketing_requisition_items
     where requisition_id = p_req order by id for update
  loop
    v_left := it.qty - it.released;
    if v_left <= 0 then continue; end if;

    if coalesce(it.sku, '') = '' then
      raise exception '% is not registered in Products. Decline this request and use Request Purchasing.', it.material_name;
    end if;

    select qty into v_have from public.inventory_products where sku = it.sku and archived = false;
    if not found then
      raise exception '% is not an active product. Decline this request and use Request Purchasing.', it.material_name;
    end if;
    if v_left > v_have then
      raise exception 'Not enough stock for %: need %, only % on hand. Decline this request instead.',
        it.material_name, trim_scale(v_left), trim_scale(v_have);
    end if;

    insert into public.inventory_movements (type, sku, qty, party, reason, reference)
    values ('out', it.sku, v_left, 'Marketing & Design', 'Requisition Accepted', p_req);

    update public.marketing_requisition_items set released = it.qty where id = it.id;
    v_n := v_n + 1;
  end loop;

  update public.marketing_requisitions
     set inventory_confirmed = true, status = 'Completed'
   where id = p_req;

  delete from public.inventory_requisition_checks where requisition_id = p_req;

  begin
    perform public.marketing_log(p_req, 'Inventory', 'Accepted by Inventory: stock deducted',
      'Requisition ' || p_req || ' was accepted by Inventory', 'Requisition', 'green');
  exception when others then null;
  end;

  return jsonb_build_object('duplicate', false, 'status', 'Completed', 'items', v_n);
end;
$$;


ALTER FUNCTION "public"."inventory_accept_requisition"("p_req" "text", "p_request_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_apply_movement"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_qty numeric;
begin
  select qty into v_qty from public.inventory_products where sku = new.sku for update;
  if not found then
    raise exception 'Product % not found', new.sku;
  end if;

  if new.type = 'out' then
    if new.qty > v_qty then
      raise exception 'Only % on hand for %', v_qty, new.sku;
    end if;
    update public.inventory_products set qty = qty - new.qty, updated_at = now() where sku = new.sku;
    new.ref_no := 'SO-' || to_char(new.movement_date, 'YYYY') || '-' ||
                  lpad(nextval('public.inventory_out_seq')::text, 4, '0');
  else
    update public.inventory_products set qty = qty + new.qty, updated_at = now() where sku = new.sku;
    new.ref_no := 'SI-' || to_char(new.movement_date, 'YYYY') || '-' ||
                  lpad(nextval('public.inventory_in_seq')::text, 4, '0');
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."inventory_apply_movement"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_archive_product"("p_sku" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  select sku, qty, archived into r from public.inventory_products where sku = p_sku for update;
  if not found then raise exception 'Product not found.'; end if;
  if r.archived then raise exception 'Product is already archived.'; end if;
  if r.qty > 0 then raise exception 'Only out of stock products can be archived.'; end if;
  if exists (select 1 from public.inventory_purchase_requests
              where sku = p_sku and status not in ('Rejected', 'Stocked', 'Cancelled')) then
    raise exception 'This product has an open purchasing request.';
  end if;
  update public.inventory_products set archived = true, updated_at = now() where sku = p_sku;
end;
$$;


ALTER FUNCTION "public"."inventory_archive_product"("p_sku" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_create_purchase_request"("p_source" "text", "p_sku" "text", "p_item_name" "text", "p_unit" "text", "p_qty" numeric, "p_origin_department" "text", "p_requisition_id" "text", "p_inventory_decision" "text", "p_notes" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_req  boolean := (coalesce(p_source, '') = 'requisition');
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_name text := trim(coalesce(p_item_name, ''));
  v_code text;
  v_id   bigint;
  v_dept text;
  v_p    record;
  v_r    record;
  v_i    record;
  v_onhand numeric;
  v_short  numeric;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  if coalesce(p_source, '') not in ('inventory', 'requisition') then raise exception 'Invalid request source.'; end if;
  if v_name = '' then raise exception 'Product name is required.'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Enter a quantity greater than zero.'; end if;
  if p_inventory_decision is not null and p_inventory_decision not in ('Accepted', 'Rejected') then
    raise exception 'Invalid inventory decision.';
  end if;

  if v_req then
    if coalesce(p_requisition_id, '') = '' then raise exception 'Requisition is required.'; end if;

    select id, status, inventory_confirmed into v_r
      from public.marketing_requisitions where id = p_requisition_id for update;
    if not found then raise exception 'Requisition not found.'; end if;
    if v_r.status not in ('Approved', 'Partial') then
      raise exception 'Only approved requisitions that are not finished can request purchasing.';
    end if;
    if not v_r.inventory_confirmed then
      raise exception 'Confirm the stock check first, then request purchasing.';
    end if;

    select i.qty, i.released, i.sku into v_i
      from public.marketing_requisition_items i
     where i.requisition_id = p_requisition_id
       and ((v_sku is not null and i.sku = v_sku)
         or (v_sku is null and lower(i.material_name) = lower(v_name)))
     order by i.id limit 1;
    if not found then raise exception 'This material is not part of the requisition.'; end if;

    select coalesce((select qty from public.inventory_products
                      where sku = v_i.sku and archived = false), 0) into v_onhand;
    v_short := greatest(v_i.qty - v_i.released - v_onhand, 0);
    if v_short <= 0 then raise exception 'There is no shortage for this material.'; end if;
    if p_qty > v_short then
      raise exception 'Only the shortage can be requested (% for this material).', trim_scale(v_short);
    end if;
  else
    if v_sku is null then raise exception 'Choose a product.'; end if;
    select qty, min_level, archived into v_p from public.inventory_products where sku = v_sku;
    if not found then raise exception 'Product not found.'; end if;
    if not v_p.archived and v_p.qty > v_p.min_level then
      raise exception 'Only low or out of stock products can be sent to purchasing.';
    end if;
  end if;

  if v_req and exists (select 1 from public.purchase_requests where requisition_id=p_requisition_id and status not in ('Rejected','Cancelled','Completed','Received') and ((v_sku is not null and product_sku=v_sku) or lower(item)=lower(v_name))) then
    raise exception 'A linked purchase request already exists for this item. Review purchasing before submitting again.';
  end if;
  if exists (
    select 1 from public.inventory_purchase_requests
     where status not in ('Rejected', 'Stocked', 'Cancelled')
       and ((not v_req and sku = v_sku)
         or (v_req and requisition_id = p_requisition_id and lower(item_name) = lower(v_name)))
  ) then
    raise exception 'A purchasing request is already open for this item.';
  end if;

  v_dept := case when v_req then coalesce(nullif(trim(p_origin_department), ''), 'Marketing & Design')
                 else 'Inventory' end;

  insert into public.inventory_purchase_requests
    (code, source, sku, item_name, unit, qty, origin_department, requisition_id,
     inventory_decision, notes, admin_status, status)
  values
    ('PUR-' || lpad(nextval('public.inventory_purchase_seq')::text, 4, '0'),
     p_source, v_sku, v_name, coalesce(nullif(trim(p_unit), ''), 'pcs'), p_qty, v_dept,
     case when v_req then p_requisition_id end,
     case when v_req then coalesce(p_inventory_decision, 'Rejected') end,
     coalesce(trim(p_notes), ''),
     'Approved',
     'With Purchasing')
  returning code, id into v_code, v_id;

  perform public.inventory_forward_ipr(v_id);
  if v_req then
    begin
      insert into public.marketing_notifications (message, source, tone, kind, req_id)
      values ('Inventory requested purchasing of ' || trim_scale(p_qty)::text || ' ' ||
              coalesce(nullif(trim(p_unit), ''), 'pcs') || ' of ' || v_name ||
              ' for requisition ' || p_requisition_id,
              'Purchasing', 'yellow', 'purchasing', p_requisition_id);
    exception when others then null;
    end;
  end if;

  return v_code;
end;
$$;


ALTER FUNCTION "public"."inventory_create_purchase_request"("p_source" "text", "p_sku" "text", "p_item_name" "text", "p_unit" "text", "p_qty" numeric, "p_origin_department" "text", "p_requisition_id" "text", "p_inventory_decision" "text", "p_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_decline_requisition"("p_req" "text", "p_reason" "text" DEFAULT 'Insufficient stock'::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE r record;
BEGIN
 IF auth.uid() IS NULL OR public.current_department() IS DISTINCT FROM 'inventory' THEN RAISE EXCEPTION 'Only Inventory staff can decline.'; END IF;
 IF length(trim(coalesce(p_reason,''))) < 5 THEN RAISE EXCEPTION 'Enter a reason of at least five characters.'; END IF;
 SELECT * INTO r FROM public.marketing_requisitions WHERE id=p_req FOR UPDATE;
 IF NOT FOUND OR r.status NOT IN ('Approved','Partial') THEN RAISE EXCEPTION 'Requisition is not open.'; END IF;
 IF EXISTS (SELECT 1 FROM public.inventory_purchase_requests WHERE requisition_id=p_req AND status NOT IN ('Rejected','Stocked','Cancelled')) OR EXISTS (SELECT 1 FROM public.purchase_requests WHERE requisition_id=p_req AND status NOT IN ('Rejected','Cancelled','Completed','Received')) THEN RAISE EXCEPTION 'Resolve linked purchasing before declining remaining items.'; END IF;
 INSERT INTO public.inventory_requisition_checks(requisition_id,decision,reason) VALUES(p_req,'Declined',trim(p_reason)) ON CONFLICT(requisition_id) DO UPDATE SET reason=excluded.reason;
 PERFORM set_config('pynx.inventory_decline','on',true);
 UPDATE public.marketing_requisitions SET status='Rejected',remarks='Inventory decline: '||trim(p_reason) WHERE id=p_req;
 PERFORM set_config('pynx.inventory_decline','off',true);
END; $$;


ALTER FUNCTION "public"."inventory_decline_requisition"("p_req" "text", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_design_check"("p_design" "text", "p_available" boolean) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d record; m record; v_sku text; v_on numeric; v_short boolean := false;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  select id, status, inventory_check into d from public.marketing_designs where id = p_design for update;
  if not found then raise exception 'Project not found.'; end if;
  if d.status <> 'Approved' or d.inventory_check <> 'Waiting' then
    raise exception 'This project is not waiting for an Inventory check.';
  end if;

  for m in select * from public.marketing_design_materials where design_id = p_design order by id loop
    v_sku := null; v_on := null;
    select p.sku, p.qty into v_sku, v_on
      from public.inventory_products p
     where p.archived = false
       and ((coalesce(m.sku, '') <> '' and p.sku = m.sku) or lower(p.name) = lower(m.material_name))
     order by (p.sku = m.sku) desc
     limit 1;
    if m.qty > coalesce(v_on, 0) then v_short := true; end if;
    if v_sku is not null and coalesce(m.sku, '') = '' then
      update public.marketing_design_materials set sku = v_sku where id = m.id;
    end if;
  end loop;

  if p_available and v_short then raise exception 'Not enough stock to accept this project.'; end if;
  if not p_available and not v_short then
    raise exception 'Stock is enough for every product, so this project cannot be declined.';
  end if;

  update public.marketing_designs
     set inventory_check = case when p_available then 'Available' else 'Unavailable' end
   where id = p_design;
end;
$$;


ALTER FUNCTION "public"."inventory_design_check"("p_design" "text", "p_available" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_design_to_purchasing"("p_design" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d record; m record; v_sku text; v_name text; v_on numeric; v_short numeric; v_ipr bigint; n integer := 0;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  select id, name, status, inventory_check, sent_to_purchasing into d
    from public.marketing_designs where id = p_design for update;
  if not found then raise exception 'Project not found.'; end if;
  if d.status <> 'Approved' or d.inventory_check <> 'Unavailable' or d.sent_to_purchasing then
    raise exception 'This project cannot be sent to Purchasing right now.';
  end if;

  for m in select * from public.marketing_design_materials where design_id = p_design order by id loop
    v_sku := null; v_name := null; v_on := null;
    select p.sku, p.name, p.qty into v_sku, v_name, v_on
      from public.inventory_products p
     where p.archived = false
       and ((coalesce(m.sku, '') <> '' and p.sku = m.sku) or lower(p.name) = lower(m.material_name))
     order by (p.sku = m.sku) desc
     limit 1;
    v_short := m.qty - coalesce(v_on, 0);

    if v_short > 0 and not exists (
      select 1 from public.inventory_purchase_requests
       where design_id = p_design and lower(item_name) = lower(m.material_name)
         and status not in ('Rejected', 'Stocked', 'Cancelled')
    ) then
      insert into public.inventory_purchase_requests
        (code, source, sku, item_name, unit, qty, origin_department, design_id,
         inventory_decision, notes, admin_status, admin_at, status)
      values
        ('PUR-' || lpad(nextval('public.inventory_purchase_seq')::text, 4, '0'),
         'design', v_sku, coalesce(v_name, m.material_name), m.unit, v_short, 'Marketing & Design', p_design,
         'Rejected', 'Design project ' || p_design || ' · ' || d.name, 'Approved', now(), 'With Purchasing')
      returning id into v_ipr;

      perform set_config('pynx.as_dept', 'Inventory', true);
      insert into public.purchasing_requests (design_id, sku, product_name, unit, qty)
      values (p_design, coalesce(v_sku, ''), coalesce(v_name, m.material_name), m.unit, v_short);
      perform set_config('pynx.as_dept', '', true);

      perform public.inventory_forward_ipr(v_ipr);
      n := n + 1;
    end if;
  end loop;

  if n = 0 then
    -- stock was refilled in the meantime, so nothing is short any more
    update public.marketing_designs set inventory_check = 'Available' where id = p_design;
    return;
  end if;
  update public.marketing_designs set sent_to_purchasing = true where id = p_design;
end;
$$;


ALTER FUNCTION "public"."inventory_design_to_purchasing"("p_design" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_forward_ipr"("p_id" bigint) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record; v_sup bigint; v_pr bigint; v_sku text; v_cost numeric := 0; v_note text;
begin
  select * into r from public.inventory_purchase_requests where id = p_id for update;
  if not found then return; end if;
  if r.purchase_request_id is not null then return; end if;
  if to_regclass('public.purchase_requests') is null or to_regclass('public.suppliers') is null then
    return;
  end if;

  v_sku := nullif(r.sku, '');
  if v_sku is null then
    select sku into v_sku from public.inventory_products
     where lower(name) = lower(r.item_name) and not archived limit 1;
  end if;
  if v_sku is not null then
    select unit_cost into v_cost from public.inventory_products where sku = v_sku;
  end if;

  select s.id into v_sup from public.suppliers s join public.inventory_products p on lower(s.name)=lower(p.supplier) where p.sku=v_sku and s.status='Active' limit 1;

  if r.qty <> trunc(r.qty) then raise exception 'Fractional purchasing requires the future quantity migration.'; end if;
  begin
    insert into public.purchase_requests
      (requisition_id, product_sku, item, qty, supplier_id, est_cost, status, created_by, inventory_request_id)
    values (nullif(r.requisition_id, ''), v_sku, r.item_name, ceil(r.qty), v_sup,
            ceil(r.qty) * coalesce(v_cost, 0), 'Pending', auth.uid(), p_id)
    returning id into v_pr;
  exception when others then
    raise exception 'Could not send % to Procurement: %', r.code, sqlerrm;
  end;

  update public.inventory_purchase_requests set purchase_request_id = v_pr where id = p_id;

  if nullif(r.requisition_id, '') is not null then
    v_note := 'Shortage forwarded for Finance budget approval: ' || r.item_name || ' x' || ceil(r.qty)::int;
    perform set_config('rw.note', v_note, true);
    update public.requisition_workflow set workflow_stage = 'Awaiting Procurement'
     where source_table = 'marketing' and source_id = r.requisition_id and workflow_stage = 'Inventory Validation';
  end if;
end;
$$;


ALTER FUNCTION "public"."inventory_forward_ipr"("p_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_next_sku"() RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v text;
begin
  loop
    v := 'INV-' || lpad(nextval('public.inventory_product_seq')::text, 3, '0');
    exit when not exists (select 1 from public.inventory_products where sku = v);
  end loop;
  return v;
end;
$$;


ALTER FUNCTION "public"."inventory_next_sku"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_product_before_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if coalesce(trim(new.sku), '') = '' then
    new.sku := public.inventory_next_sku();
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."inventory_product_before_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_project_request_shortage"("p_design" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE d record;
BEGIN
  IF auth.uid() IS NULL OR public.current_department() IS DISTINCT FROM 'inventory' THEN
    RAISE EXCEPTION 'Only Inventory can request project materials.';
  END IF;
  SELECT status, inventory_check, sent_to_purchasing INTO d FROM public.marketing_designs WHERE id=p_design FOR UPDATE;
  IF NOT FOUND OR d.status IS DISTINCT FROM 'Approved' OR coalesce(d.sent_to_purchasing,false) THEN
    RAISE EXCEPTION 'Project is not eligible for shortage purchasing.';
  END IF;
  IF d.inventory_check = 'Waiting' THEN
    PERFORM public.inventory_design_check(p_design,false);
  ELSIF d.inventory_check IS DISTINCT FROM 'Unavailable' THEN
    RAISE EXCEPTION 'Project requires a new material review before purchasing.';
  END IF;
  PERFORM public.inventory_design_to_purchasing(p_design);
END;
$$;


ALTER FUNCTION "public"."inventory_project_request_shortage"("p_design" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_receive_purchase"("p_id" bigint) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record; v_sku text; v_qty numeric; v_party text;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  select * into r from public.inventory_purchase_requests where id = p_id for update;
  if not found then raise exception 'Purchase request not found.'; end if;
  if r.status <> 'Delivered' then raise exception 'This delivery is not waiting to be added to inventory.'; end if;

  v_qty := coalesce(r.delivered_qty, r.qty);
  v_sku := nullif(r.sku, '');

  if v_sku is null then
    select sku into v_sku from public.inventory_products
     where lower(name) = lower(r.item_name) order by archived limit 1;
  end if;

  if v_sku is null then
    v_sku := public.inventory_next_sku();
  end if;

  if not exists (select 1 from public.inventory_products where sku = v_sku) then
    insert into public.inventory_products (sku, name, supplier, category, unit)
    values (v_sku, r.item_name, 'House of Fabrics',
            case when r.item_name ilike '%bikini%' then 'Bikini' else 'Cap' end, r.unit);
  end if;

  update public.inventory_products set archived = false, updated_at = now()
   where sku = v_sku and archived = true;

  select coalesce(nullif(supplier, ''), 'House of Fabrics') into v_party
    from public.inventory_products where sku = v_sku;

  insert into public.inventory_movements (type, sku, qty, party, reference)
  values ('in', v_sku, v_qty, v_party, r.code);

  if r.requisition_id is not null then
    begin
      update public.marketing_requisition_items set sku = v_sku
       where requisition_id = r.requisition_id
         and lower(material_name) = lower(r.item_name)
         and coalesce(sku, '') = '';
    exception when others then null;
    end;
  end if;

  update public.inventory_purchase_requests
     set status = 'Stocked', stocked_at = now(), sku = v_sku
   where id = p_id;
end;
$$;


ALTER FUNCTION "public"."inventory_receive_purchase"("p_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_record_delivery"("p_delivery" "text", "p_accepted" numeric DEFAULT NULL::numeric) RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  return public.inventory_stock_in_delivery(p_delivery, p_accepted);
end;
$$;


ALTER FUNCTION "public"."inventory_record_delivery"("p_delivery" "text", "p_accepted" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_stock_in_delivery"("p_delivery" "text", "p_accepted" numeric DEFAULT NULL::numeric) RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  d record; i public.inventory_purchase_requests%rowtype;
  v_ref text; v_acc numeric; v_item text; v_party text; v_po text;
  v_sku text; v_linked boolean := false; v_cat text; v_unit text;
begin
  select * into d from public.deliveries where id::text = p_delivery for update;
  if not found then return 'missing'; end if;
  if d.status not in ('Completed', 'With Issues') then return 'not-inspected'; end if;

  v_ref := 'Delivery stock-in: ' || d.code;
  if exists (select 1 from public.inventory_movements where reference in (d.code, v_ref)) then return 'done'; end if;

  v_acc := coalesce(p_accepted, d.accepted_qty);
  if v_acc is null or v_acc <= 0 then return 'no-accepted'; end if;

  select po.item, po.code into v_item, v_po from public.purchase_orders po where po.id = d.purchase_order_id;
  select s.name into v_party from public.suppliers s where s.id = d.supplier_id;

  select * into i from public.inventory_purchase_requests
   where (v_po is not null and po_code = v_po) or delivery_code = d.code
   order by id limit 1;
  v_linked := found;

  if coalesce(trim(v_item), '') = '' then
    v_item := null;
    if v_linked then v_item := i.item_name; end if;
  end if;
  if v_item is null then return 'no-product'; end if;

  if v_linked then v_sku := nullif(i.sku, ''); end if;
  if v_sku is not null and not exists (select 1 from public.inventory_products where sku = v_sku) then
    v_sku := null;
  end if;
  if v_sku is null then
    select sku into v_sku from public.inventory_products
     where lower(name) = lower(v_item) order by archived limit 1;
  end if;

  if v_sku is null and v_linked then
    v_sku  := public.inventory_next_sku();
    v_cat  := case when v_item ilike '%bikini%' then 'Bikini' else 'Cap' end;
    v_unit := coalesce(nullif(i.unit, ''), 'pcs');
    insert into public.inventory_products (sku, name, supplier, category, unit)
    values (v_sku, v_item, 'House of Fabrics', v_cat, v_unit);
  end if;
  if v_sku is null then return 'no-product'; end if;

  update public.inventory_products set archived = false, updated_at = now()
   where sku = v_sku and archived = true;

  insert into public.inventory_movements (type, sku, qty, party, reference)
  values ('in', v_sku, v_acc, coalesce(v_party, 'House of Fabrics'), v_ref);

  update public.deliveries set accepted_qty = v_acc where id = d.id and accepted_qty is distinct from v_acc;

  if v_linked then
    update public.inventory_purchase_requests
       set status = 'Stocked', stocked_at = now(), sku = v_sku,
           delivered_qty = coalesce(delivered_qty, v_acc),
           delivered_at  = coalesce(delivered_at, now()),
           delivery_code = coalesce(delivery_code, d.code)
     where id = i.id;

    if i.requisition_id is not null and to_regclass('public.marketing_requisition_items') is not null then
      begin
        update public.marketing_requisition_items set sku = v_sku
         where requisition_id = i.requisition_id
           and lower(material_name) = lower(i.item_name)
           and coalesce(sku, '') = '';
      exception when others then null;
      end;
    end if;
    if i.design_id is not null and to_regclass('public.marketing_design_materials') is not null then
      begin
        update public.marketing_design_materials set sku = v_sku
         where design_id = i.design_id
           and lower(material_name) = lower(i.item_name)
           and coalesce(sku, '') = '';
      exception when others then null;
      end;
    end if;
  end if;

  return 'added';
end;
$$;


ALTER FUNCTION "public"."inventory_stock_in_delivery"("p_delivery" "text", "p_accepted" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_sync_deliveries"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d record; n integer := 0;
begin
  if not public.is_inventory_staff() then return 0; end if;
  if to_regclass('public.deliveries') is null then return 0; end if;
  for d in
    select id from public.deliveries
     where status = 'Completed' and coalesce(accepted_qty, 0) > 0
     order by id
  loop
    begin
      if public.inventory_stock_in_delivery(d.id::text, null) = 'added' then n := n + 1; end if;
    exception when others then
      raise warning 'Delivery % was skipped: %', d.id, sqlerrm;
    end;
  end loop;
  return n;
end;
$$;


ALTER FUNCTION "public"."inventory_sync_deliveries"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_touch"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


ALTER FUNCTION "public"."inventory_touch"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."inventory_update_product"("p_sku" "text", "p_name" "text", "p_category" "text", "p_location" "text", "p_unit" "text", "p_qty" numeric, "p_min_level" numeric, "p_unit_cost" numeric) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_old numeric; v_diff numeric;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can edit products.'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Product name is required.'; end if;
  if p_category is null or p_category not in ('Bikini', 'Cap') then raise exception 'Category must be Bikini or Cap.'; end if;
  if coalesce(trim(p_unit), '') = '' then raise exception 'Unit is required.'; end if;
  if coalesce(p_qty, 0) < 0 or coalesce(p_min_level, 0) < 0 or coalesce(p_unit_cost, 0) < 0 then
    raise exception 'Numbers cannot be negative.';
  end if;

  select qty into v_old from public.inventory_products where sku = p_sku for update;
  if not found then raise exception 'Product % not found.', p_sku; end if;

  update public.inventory_products
     set name = trim(p_name), category = p_category, location = coalesce(trim(p_location), ''),
         unit = trim(p_unit), min_level = coalesce(p_min_level, 0), unit_cost = coalesce(p_unit_cost, 0),
         updated_at = now()
   where sku = p_sku;

  v_diff := round(coalesce(p_qty, 0) - v_old, 3);
  if v_diff > 0 then
    insert into public.inventory_movements (type, sku, qty, party, reference)
    values ('in', p_sku, v_diff, 'Stock adjustment', 'Product edit');
  elsif v_diff < 0 then
    insert into public.inventory_movements (type, sku, qty, reason, party, reference)
    values ('out', p_sku, -v_diff, 'Adjustment', 'Inventory', 'Product edit');
  end if;

  return jsonb_build_object('sku', p_sku, 'qty_changed', v_diff <> 0);
end;
$$;


ALTER FUNCTION "public"."inventory_update_product"("p_sku" "text", "p_name" "text", "p_category" "text", "p_location" "text", "p_unit" "text", "p_qty" numeric, "p_min_level" numeric, "p_unit_cost" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_admin_user"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and lower(p.department) = 'admin'
  );
$$;


ALTER FUNCTION "public"."is_admin_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_inventory_staff"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'inventory', false) $$;


ALTER FUNCTION "public"."is_inventory_staff"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_marketing_staff"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'marketing', false) $$;


ALTER FUNCTION "public"."is_marketing_staff"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_purchasing_staff"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'procurement', false) $$;


ALTER FUNCTION "public"."is_purchasing_staff"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."logistics_submit_requisition"("p_purpose" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_id bigint; v_code text; v_it jsonb; v_sku text; v_qty numeric; v_p public.inventory_products%rowtype;
  v_n int := 0; v_first_name text; v_first_qty numeric; v_seen text[] := '{}';
begin
  if auth.uid() is null or coalesce(public.rw_dept(), '') not like 'logistics%' then
    raise exception 'Only Logistics can submit Logistics requisitions.';
  end if;
  if length(btrim(coalesce(p_purpose, ''))) < 2 then raise exception 'Enter the project or purpose.'; end if;
  if length(btrim(coalesce(p_reason, ''))) < 10 then
    raise exception 'Explain why you need these materials (at least 10 characters).';
  end if;
  if p_needed_by is null or p_needed_by < (now() at time zone 'Asia/Manila')::date then
    raise exception 'The needed-by date cannot be in the past.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one material.';
  end if;

  for v_it in select * from jsonb_array_elements(p_items) loop
    v_sku := coalesce(v_it->>'sku', '');
    v_qty := (v_it->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'Every material needs a quantity greater than zero.'; end if;
    select * into v_p from public.inventory_products where sku = v_sku and not archived;
    if not found then raise exception 'Choose every material from the inventory list.'; end if;
    if v_sku = any (v_seen) then raise exception '% is listed more than once.', v_p.name; end if;
    v_seen := v_seen || v_sku;
    v_n := v_n + 1;
    if v_n = 1 then v_first_name := v_p.name; v_first_qty := v_qty; end if;
  end loop;

  -- item / qty on the parent row stay filled (summary of the first line) for older screens
  insert into public.logistics_requisitions (item, qty, purpose, reason, needed_by, status, created_by)
  values (v_first_name || case when v_n > 1 then ' +' || (v_n - 1) || ' more' else '' end,
          greatest(1, ceil(v_first_qty))::int, btrim(p_purpose), btrim(p_reason), p_needed_by, 'Pending', auth.uid())
  returning id, code into v_id, v_code;

  for v_it in select * from jsonb_array_elements(p_items) loop
    insert into public.logistics_requisition_items (requisition_id, sku, item, unit, qty)
    select v_id, p.sku, p.name, p.unit, (v_it->>'qty')::numeric
      from public.inventory_products p where p.sku = v_it->>'sku';
  end loop;
  return coalesce(v_code, v_id::text);
end $$;


ALTER FUNCTION "public"."logistics_submit_requisition"("p_purpose" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_check_low_stock"("p_sku" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record;
begin
  if current_setting('pynx.seeding', true) = 'on' then return; end if;
  for r in
    select sku, name, unit, qty::numeric as q, min_level::numeric as m, archived
      from public.inventory_products where p_sku is null or sku = p_sku
  loop
    if not r.archived and r.q <= r.m then
      insert into public.marketing_stock_alerts (sku) values (r.sku) on conflict do nothing;
      if found then
        insert into public.marketing_notifications (message, source, tone, kind, ref_sku)
        values (case when r.q <= 0
                  then 'Out of stock: ' || r.name || ' has none left in Inventory'
                  else 'Low stock: ' || r.name || ' is down to ' || trim_scale(r.q)::text || ' ' || r.unit
                       || ' (minimum ' || trim_scale(r.m)::text || ')' end,
                'Stock', 'red', 'stock', r.sku);
      end if;
    else
      delete from public.marketing_stock_alerts where sku = r.sku;
    end if;
  end loop;
end;
$$;


ALTER FUNCTION "public"."marketing_check_low_stock"("p_sku" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_demo_design_step"("p_design" "text", "p_action" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d public.marketing_designs%rowtype; n int;
begin
  if not public.is_marketing_staff() then raise exception 'Not allowed.'; end if;
  select * into d from public.marketing_designs where id = p_design for update;
  if not found then raise exception 'Project not found.'; end if;

  if p_action = 'approve' and d.status = 'Ongoing' and not d.returned then
    update public.marketing_designs
       set status = 'Approved', admin_remarks = 'Approved. Products sent to Inventory.' where id = p_design;
  elsif p_action = 'return' and d.status = 'Ongoing' and not d.returned then
    update public.marketing_designs
       set returned = true, admin_remarks = 'Please revise the design details and resubmit.' where id = p_design;
  elsif p_action = 'has_stock' and d.status = 'Approved' and d.inventory_check = 'Waiting' then
    update public.marketing_designs set inventory_check = 'Available' where id = p_design;
  elsif p_action = 'no_stock' and d.status = 'Approved' and d.inventory_check = 'Waiting' then
    update public.marketing_designs set inventory_check = 'Unavailable' where id = p_design;
  elsif p_action = 'to_purchasing' and d.inventory_check = 'Unavailable' and not d.sent_to_purchasing then
    perform set_config('pynx.as_dept', 'Inventory', true);
    insert into public.purchasing_requests (design_id, sku, product_name, unit, qty)
      select m.design_id, m.sku, m.material_name, m.unit, m.qty - coalesce(ip.qty, 0)
        from public.marketing_design_materials m
        left join public.inventory_products ip on m.sku <> '' and ip.sku = m.sku
       where m.design_id = p_design and m.qty - coalesce(ip.qty, 0) > 0;
    get diagnostics n = row_count;
    if n = 0 then
      insert into public.purchasing_requests (design_id, sku, product_name, unit, qty)
        select design_id, sku, material_name, unit, qty
          from public.marketing_design_materials where design_id = p_design;
    end if;
    perform set_config('pynx.as_dept', '', true);
    update public.marketing_designs set sent_to_purchasing = true where id = p_design;
  elsif p_action in ('purchased_in', 'purchased_out') and d.sent_to_purchasing
        and exists (select 1 from public.purchasing_requests where design_id = p_design and status = 'Requested') then
    update public.purchasing_requests
       set status = 'Purchased', in_inventory = (p_action = 'purchased_in')
     where design_id = p_design and status = 'Requested';
  elsif p_action = 'arrived'
        and exists (select 1 from public.purchasing_requests
                     where design_id = p_design and status = 'Purchased' and not in_inventory) then
    update public.purchasing_requests set in_inventory = true
     where design_id = p_design and status = 'Purchased' and not in_inventory;
  else
    raise exception 'That step is not available for this project right now.';
  end if;
end;
$$;


ALTER FUNCTION "public"."marketing_demo_design_step"("p_design" "text", "p_action" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_demo_step"("p_req" "text", "p_action" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r public.marketing_requisitions%rowtype; v_done boolean;
begin
  if not public.is_marketing_staff() then raise exception 'Not allowed.'; end if;
  select * into r from public.marketing_requisitions where id = p_req for update;
  if not found then raise exception 'Requisition not found.'; end if;

  if p_action = 'approve' and r.status = 'Pending' then
    update public.marketing_requisitions
       set status = 'Approved', remarks = 'Approved. Proceed with Inventory checking.' where id = p_req;
  elsif p_action = 'reject' and r.status = 'Pending' then
    update public.marketing_requisitions
       set status = 'Rejected', remarks = 'Please revise the quantity or purpose and resubmit.' where id = p_req;
  elsif p_action = 'confirm' and r.status = 'Approved' and not r.inventory_confirmed then
    update public.marketing_requisitions set inventory_confirmed = true where id = p_req;
  elsif p_action in ('release_partial', 'release_all') and r.inventory_confirmed
        and r.status in ('Approved', 'Partial') then
    update public.marketing_requisition_items
       set released = least(qty, released + case when p_action = 'release_all'
                                                 then qty - released
                                                 else greatest(1, floor((qty - released) / 2)) end)
     where requisition_id = p_req and released < qty;
    select not exists (select 1 from public.marketing_requisition_items
                        where requisition_id = p_req and released < qty) into v_done;
    update public.marketing_requisitions
       set status = case when v_done then 'Completed' else 'Partial' end where id = p_req;
  else
    raise exception 'That step is not available for this request right now.';
  end if;
end;
$$;


ALTER FUNCTION "public"."marketing_demo_step"("p_req" "text", "p_action" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_design_admin_decide"("p_design" "text", "p_approve" boolean, "p_remarks" "text" DEFAULT ''::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d record;
begin
  if coalesce(public.current_department(), '') <> 'admin' then
    raise exception 'Only Admin can approve or return design projects.';
  end if;
  select id, status, returned into d from public.marketing_designs where id = p_design for update;
  if not found then raise exception 'Project not found.'; end if;
  if d.status <> 'Ongoing' or d.returned then
    raise exception 'This project is not waiting for Admin.';
  end if;

  if p_approve then
    update public.marketing_designs
       set status = 'Approved', inventory_check = 'Waiting', sent_to_purchasing = false,
           admin_remarks = coalesce(nullif(trim(p_remarks), ''), 'Approved. Products sent to Inventory.')
     where id = p_design;
  else
    if length(trim(coalesce(p_remarks, ''))) < 5 then
      raise exception 'Enter a reason for returning the project (at least 5 characters).';
    end if;
    update public.marketing_designs
       set returned = true, admin_remarks = trim(p_remarks)
     where id = p_design;
  end if;
end;
$$;


ALTER FUNCTION "public"."marketing_design_admin_decide"("p_design" "text", "p_approve" boolean, "p_remarks" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_design_before_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if new.id is null or new.id = '' then
    new.id := 'DP-' || lpad(nextval('public.marketing_design_seq')::text, 3, '0');
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_design_before_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_log"("p_req" "text", "p_by" "text", "p_event" "text", "p_notice" "text", "p_source" "text", "p_tone" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  insert into public.marketing_requisition_events (requisition_id, by_dept, message)
  values (p_req, p_by, p_event);
  if p_notice is not null then
    insert into public.marketing_notifications (message, source, tone, kind, req_id)
    values (p_notice, coalesce(p_source, 'Requisition'), coalesce(p_tone, 'blue'), 'requisition', p_req);
  end if;
end;
$$;


ALTER FUNCTION "public"."marketing_log"("p_req" "text", "p_by" "text", "p_event" "text", "p_notice" "text", "p_source" "text", "p_tone" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_low_stock_trigger"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  perform public.marketing_check_low_stock(new.sku);
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_low_stock_trigger"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_refresh_alerts"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if public.is_marketing_staff() then perform public.marketing_check_low_stock(null); end if;
end;
$$;


ALTER FUNCTION "public"."marketing_refresh_alerts"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_req_after_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  perform public.marketing_log(new.id, 'Marketing',
    'Requisition submitted by the Marketing Department to Admin for approval', null, null, null);
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_req_after_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_req_after_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_first text; v_n int; v_label text; v_rel text; v_note text;
  v_status_changed  boolean := new.status is distinct from old.status;
  v_confirm_changed boolean := new.inventory_confirmed and not old.inventory_confirmed;
begin
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if not v_status_changed and not v_confirm_changed and new.status <> 'Partial' then return new; end if;

  select material_name into v_first
    from public.marketing_requisition_items where requisition_id = new.id order by id limit 1;
  select count(*) into v_n
    from public.marketing_requisition_items where requisition_id = new.id;
  v_label := new.id || ' (' || coalesce(v_first, 'materials')
             || case when v_n > 1 then ' +' || (v_n - 1) || ' more' else '' end || ')';
  select string_agg(trim_scale(released)::text || ' of ' || trim_scale(qty)::text || ' ' || unit, '; ' order by id)
    into v_rel
    from public.marketing_requisition_items where requisition_id = new.id and released > 0;
  v_note := case when coalesce(new.remarks, '') <> '' then ': ' || new.remarks else '' end;

  if v_status_changed or new.status = 'Partial' then
    if new.status = 'Approved' then
      perform public.marketing_log(new.id, 'Admin', 'Approved by Admin' || v_note,
        v_label || ' was approved by Admin', 'Requisition', 'green');
    elsif new.status = 'Rejected' and coalesce(current_setting('pynx.inventory_decline', true),'') = 'on' then
      perform public.marketing_log(new.id, 'Inventory', 'Declined by Inventory' || v_note, v_label || ' was declined by Inventory' || v_note, 'Requisition', 'red');
    elsif new.status = 'Rejected' then
      perform public.marketing_log(new.id, 'Admin', 'Returned by Admin' || v_note,
        v_label || ' was returned by Admin', 'Requisition', 'red');
    elsif new.status = 'Partial' then
      perform public.marketing_log(new.id, 'Inventory', 'Partially released: ' || coalesce(v_rel, '—'),
        null, null, null);
    elsif new.status = 'Completed' then
      perform public.marketing_log(new.id, 'Inventory', 'Fully released to Marketing',
        null, null, null);
    end if;
  end if;

  if v_confirm_changed then
    perform public.marketing_log(new.id, 'Inventory', 'Inventory confirmed stock availability',
      null, null, null);
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_req_after_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_req_before_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if new.id is null or new.id = '' then
    new.id := 'REQ-' || lpad(nextval('public.marketing_req_seq')::text, 3, '0');
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_req_before_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_save_design"("p" "jsonb") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_id text := nullif(p->>'id', '');
  v_cur public.marketing_designs%rowtype;
  v_status text; v_progress int; v_cat text;
  m jsonb; f jsonb;
  v_sku text; v_mname text; v_unit text; v_qty numeric;
begin
  if not public.is_marketing_staff() then
    raise exception 'Only Marketing or Admin can manage design projects.';
  end if;
  if length(trim(coalesce(p->>'name', ''))) < 2 then raise exception 'Enter the project name.'; end if;

  v_cat := case lower(regexp_replace(trim(coalesce(p->>'category', '')), '\s+', ' ', 'g'))
             when 'bikini' then 'Bikini'
             when 'cap'    then 'Cap'
             when 'caps'   then 'Cap'
           end;
  if v_cat is null then
    raise exception 'Choose a category: Bikini or Cap.';
  end if;

  if v_id is null then
    v_status := 'Ongoing';
    v_progress := greatest(0, least(100, coalesce((p->>'progress')::int, 0)));
    insert into public.marketing_designs
      (name, category, status, progress, description, requirements, cover_path, submitted_from)
    values (trim(p->>'name'), v_cat, v_status, v_progress,
            coalesce(p->>'description', ''), coalesce(p->>'requirements', ''),
            nullif(p->>'cover_path', ''), 'Marketing Department')
    returning id into v_id;
  else
    select * into v_cur from public.marketing_designs where id = v_id for update;
    if not found then raise exception 'Project not found.'; end if;
    if v_cur.status = 'Ongoing' then
      v_status := 'Ongoing';
    else
      v_status := case when p->>'status' = 'Completed' then 'Completed' else 'Approved' end;
    end if;
    v_progress := case when v_status = 'Completed' then 100
                       else greatest(0, least(100, coalesce((p->>'progress')::int, 0))) end;
    update public.marketing_designs
       set name = trim(p->>'name'), category = v_cat, status = v_status, progress = v_progress,
           description = coalesce(p->>'description', ''), requirements = coalesce(p->>'requirements', ''),
           cover_path = nullif(p->>'cover_path', ''),
           returned = false,
           admin_remarks = case when v_cur.returned then '' else v_cur.admin_remarks end
     where id = v_id;
    if v_cur.status = 'Ongoing' then
      delete from public.marketing_design_materials where design_id = v_id;
    end if;
    delete from public.marketing_design_files where design_id = v_id;
  end if;

  if v_status = 'Ongoing' then
    for m in select * from jsonb_array_elements(coalesce(p->'materials', '[]'::jsonb)) loop
      if length(trim(coalesce(m->>'name', ''))) = 0 then raise exception 'Every product needs a name.'; end if;
      v_qty := (m->>'qty')::numeric;
      if v_qty is null or v_qty <= 0 then
        raise exception 'Every product needs a quantity greater than zero.';
      end if;
      v_sku := null; v_mname := null; v_unit := null;
      select sku, name, unit into v_sku, v_mname, v_unit
        from public.inventory_products
       where lower(name) = lower(trim(m->>'name')) and archived = false limit 1;
      insert into public.marketing_design_materials (design_id, sku, material_name, unit, qty)
      values (v_id, coalesce(v_sku, ''), coalesce(v_mname, trim(m->>'name')),
              coalesce(v_unit, nullif(trim(coalesce(m->>'unit', '')), ''), 'pcs'), v_qty);
    end loop;
  end if;

  for f in select * from jsonb_array_elements(coalesce(p->'files', '[]'::jsonb)) loop
    insert into public.marketing_design_files (design_id, file_name, file_size, file_type, storage_path)
    values (v_id, f->>'name', coalesce((f->>'size')::bigint, 0), coalesce(f->>'type', ''), f->>'path');
  end loop;

  return v_id;
end;
$$;


ALTER FUNCTION "public"."marketing_save_design"("p" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_submit_requisition"("p_project" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_id text; it jsonb; v_sku text; v_name text; v_unit text; v_qty numeric;
begin
  if not public.is_marketing_staff() then
    raise exception 'Only Marketing or Admin can submit requisitions.';
  end if;
  if coalesce(trim(p_project), '') = '' then raise exception 'Choose the project or purpose.'; end if;
  if length(trim(coalesce(p_reason, ''))) < 10 then
    raise exception 'Explain why you need these materials (at least 10 characters).';
  end if;
  if p_needed_by is null or p_needed_by < (now() at time zone 'Asia/Manila')::date then
    raise exception 'The needed-by date cannot be in the past.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one material.';
  end if;

  insert into public.marketing_requisitions (project, reason, needed_by)
  values (trim(p_project), trim(p_reason), p_needed_by)
  returning id into v_id;

  for it in select * from jsonb_array_elements(p_items) loop
    v_qty := (it->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then
      raise exception 'Every material needs a quantity greater than zero.';
    end if;
    v_sku := coalesce(it->>'sku', '');
    v_name := null; v_unit := null;
    select name, unit into v_name, v_unit from public.inventory_products where sku = v_sku;
    insert into public.marketing_requisition_items (requisition_id, sku, material_name, unit, qty)
    values (v_id, v_sku, coalesce(v_name, it->>'name'), coalesce(v_unit, nullif(it->>'unit', ''), 'pcs'), v_qty);
  end loop;

  return v_id;
end;
$$;


ALTER FUNCTION "public"."marketing_submit_requisition"("p_project" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."marketing_touch"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


ALTER FUNCTION "public"."marketing_touch"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."my_department"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select department from public.profiles where id = auth.uid()
$$;


ALTER FUNCTION "public"."my_department"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."procurement_prepare_request"("p_id" bigint, "p_supplier" bigint, "p_total" numeric, "p_expected" "date", "p_notes" "text", "p_submit" boolean) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE r public.purchase_requests%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR public.current_department() IS DISTINCT FROM 'procurement' THEN RAISE EXCEPTION 'Only Procurement can prepare requests.'; END IF;
 SELECT * INTO r FROM public.purchase_requests WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Request not found.'; END IF;
 IF r.status NOT IN ('Pending','Rejected') OR (r.status='Pending' AND r.procurement_submitted_at IS NOT NULL) THEN RAISE EXCEPTION 'Request is not editable.'; END IF;
 IF EXISTS(SELECT 1 FROM public.purchase_orders WHERE purchase_request_id=p_id) THEN RAISE EXCEPTION 'An order already exists.'; END IF;
 IF p_total IS NULL OR p_total<=0 OR p_total::text IN ('NaN','Infinity','-Infinity') OR p_expected IS NULL OR p_expected < (now() AT TIME ZONE 'Asia/Manila')::date OR p_submit IS NULL THEN RAISE EXCEPTION 'Enter positive cost and a valid expected date.'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.suppliers WHERE id=p_supplier AND status='Active') THEN RAISE EXCEPTION 'Choose an active supplier.'; END IF;
 IF r.status='Rejected' AND EXISTS(SELECT 1 FROM public.purchase_requests x WHERE x.id<>r.id AND x.status NOT IN ('Rejected','Cancelled') AND x.product_sku=r.product_sku AND ((r.requisition_id IS NOT NULL AND x.requisition_id=r.requisition_id) OR (r.logistics_requisition_id IS NOT NULL AND x.logistics_requisition_id=r.logistics_requisition_id) OR (r.inventory_request_id IS NOT NULL AND x.inventory_request_id=r.inventory_request_id))) THEN RAISE EXCEPTION 'Another linked request exists; review before revision.'; END IF;
 INSERT INTO public.procurement_preparation_history(purchase_request_id,action,details,actor) VALUES(p_id,CASE WHEN p_submit THEN 'Submitted' ELSE 'Draft saved' END,to_jsonb(r)||jsonb_build_object('new_supplier',p_supplier,'new_total',p_total,'new_expected',p_expected,'new_notes',p_notes),auth.uid());
 PERFORM set_config('rw.finance_ok','on',true);
 UPDATE public.purchase_requests SET supplier_id=p_supplier,est_cost=p_total,procurement_expected_date=p_expected,procurement_notes=coalesce(p_notes,''),procurement_prepared_by=auth.uid(),procurement_submitted_at=CASE WHEN p_submit THEN now() ELSE NULL END,status=CASE WHEN p_submit THEN 'Pending' ELSE status END,finance_status=CASE WHEN p_submit THEN 'Pending' ELSE finance_status END,finance_remarks=CASE WHEN p_submit THEN '' ELSE finance_remarks END,finance_by=CASE WHEN p_submit THEN NULL ELSE finance_by END,finance_at=CASE WHEN p_submit THEN NULL ELSE finance_at END,approved_by=CASE WHEN p_submit THEN NULL ELSE approved_by END WHERE id=p_id;
 IF p_submit AND r.status='Rejected' AND r.inventory_request_id IS NOT NULL THEN UPDATE public.inventory_purchase_requests SET status='With Purchasing' WHERE id=r.inventory_request_id AND status='Rejected'; END IF;
END; $$;


ALTER FUNCTION "public"."procurement_prepare_request"("p_id" bigint, "p_supplier" bigint, "p_total" numeric, "p_expected" "date", "p_notes" "text", "p_submit" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."procurement_submission_guard"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
 IF auth.uid() IS NOT NULL AND NEW.finance_status IN ('Approved','Rejected') AND NEW.finance_status IS DISTINCT FROM OLD.finance_status AND OLD.procurement_submitted_at IS NULL THEN RAISE EXCEPTION 'Procurement must submit the request before Finance decides.'; END IF;
 IF OLD.finance_status='Approved' AND (NEW.supplier_id IS DISTINCT FROM OLD.supplier_id OR NEW.est_cost IS DISTINCT FROM OLD.est_cost OR NEW.qty IS DISTINCT FROM OLD.qty OR NEW.product_sku IS DISTINCT FROM OLD.product_sku) THEN RAISE EXCEPTION 'Approved purchasing details are locked.'; END IF;
 RETURN NEW;
END; $$;


ALTER FUNCTION "public"."procurement_submission_guard"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."purchase_admin_decide"("p_id" bigint, "p_approve" boolean, "p_note" "text" DEFAULT ''::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record;
begin
  if not public.inv_is_admin() then raise exception 'Only Admin can approve or reject purchase requests.'; end if;
  select id, status into r from public.inventory_purchase_requests where id = p_id for update;
  if not found then raise exception 'Purchase request not found.'; end if;
  if r.status <> 'Pending Admin' then raise exception 'This request is no longer waiting for Admin.'; end if;

  update public.inventory_purchase_requests
     set admin_status = case when p_approve then 'Approved' else 'Rejected' end,
         status       = case when p_approve then 'With Purchasing' else 'Rejected' end,
         admin_note   = coalesce(trim(p_note), ''),
         admin_at     = now()
   where id = p_id;

  -- approved requests are handed to Procurement as an approved purchase request
  if p_approve then
    perform public.inventory_forward_ipr(p_id);
  end if;
end;
$$;


ALTER FUNCTION "public"."purchase_admin_decide"("p_id" bigint, "p_approve" boolean, "p_note" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."purchase_set_status"("p_id" bigint, "p_status" "text", "p_delivered_qty" numeric DEFAULT NULL::numeric) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record;
begin
  if coalesce(public.inv_department(), '') not in ('procurement', 'admin') then
    raise exception 'Only Purchasing or Admin can update purchasing status.';
  end if;
  select id, status, qty, ordered_at into r from public.inventory_purchase_requests where id = p_id for update;
  if not found then raise exception 'Purchase request not found.'; end if;

  if p_status = 'Ordered' and r.status = 'With Purchasing' then
    update public.inventory_purchase_requests set status = 'Ordered', ordered_at = now() where id = p_id;
  elsif p_status = 'Delivered' and r.status in ('With Purchasing', 'Ordered') then
    if coalesce(p_delivered_qty, 0) <= 0 then raise exception 'Enter the delivered quantity.'; end if;
    update public.inventory_purchase_requests
       set status = 'Delivered', delivered_qty = p_delivered_qty, delivered_at = now(),
           ordered_at = coalesce(ordered_at, now())
     where id = p_id;
  elsif p_status = 'Cancelled' and r.status in ('With Purchasing', 'Ordered') then
    update public.inventory_purchase_requests set status = 'Cancelled' where id = p_id;
  else
    raise exception 'That status change is not allowed from %.', r.status;
  end if;
end;
$$;


ALTER FUNCTION "public"."purchase_set_status"("p_id" bigint, "p_status" "text", "p_delivered_qty" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."purchasing_after_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_design text;
begin
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  select name into v_design from public.marketing_designs where id = new.design_id;
  insert into public.marketing_notifications (message, source, tone, kind, design_id)
  values (new.requested_by || ' Department requested purchasing of '
            || trim_scale(new.qty)::text || ' ' || new.unit || ' of ' || new.product_name
            || ' from Purchasing'
            || case when v_design is not null then ' for design project "' || v_design || '"' else '' end,
          'Purchasing', 'yellow', 'purchasing', new.design_id);
  return new;
end;
$$;


ALTER FUNCTION "public"."purchasing_after_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."purchasing_after_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_design text; v_what text;
begin
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  select name into v_design from public.marketing_designs where id = new.design_id;
  v_what := trim_scale(new.qty)::text || ' ' || new.unit || ' of ' || new.product_name
            || case when v_design is not null then ' (design project "' || v_design || '")' else '' end;

  if new.status = 'Purchased' and old.status <> 'Purchased' then
    insert into public.marketing_notifications (message, source, tone, kind, design_id)
    values ('Purchasing has purchased ' || v_what || '. '
              || case when new.in_inventory then 'It is already in Inventory.' else 'It is not in Inventory yet.' end,
            'Purchasing', case when new.in_inventory then 'green' else 'yellow' end, 'purchasing', new.design_id);
  elsif new.status = 'Purchased' and new.in_inventory and not old.in_inventory then
    insert into public.marketing_notifications (message, source, tone, kind, design_id)
    values (v_what || ' bought by Purchasing is now in Inventory.',
            'Purchasing', 'green', 'purchasing', new.design_id);
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."purchasing_after_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."purchasing_before_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_dept text := nullif(current_setting('pynx.as_dept', true), '');
begin
  if new.id is null or new.id = '' then
    new.id := 'PR-' || lpad(nextval('public.purchasing_req_seq')::text, 3, '0');
  end if;
  new.requested_by := coalesce(v_dept,
    case public.current_department()
      when 'procurement' then 'Purchasing'
      else initcap(public.current_department())
    end, 'Unknown');
  return new;
end;
$$;


ALTER FUNCTION "public"."purchasing_before_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_admin_decide"("p_source" "text", "p_source_id" "text", "p_decision" "text", "p_remarks" "text" DEFAULT ''::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_remarks text := btrim(coalesce(p_remarks, '')); v_status text;
begin
  if auth.uid() is null or not public.rw_is_admin() then
    raise exception 'Only Admin can approve or reject requisitions.';
  end if;
  if p_decision not in ('Approved','Rejected') then raise exception 'Decision must be Approved or Rejected.'; end if;
  if p_decision = 'Rejected' and length(v_remarks) < 5 then
    raise exception 'Enter a rejection reason (at least 5 characters).';
  end if;
  perform set_config('rw.remarks', v_remarks, true);

  if p_source = 'marketing' then
    select status into v_status from public.marketing_requisitions where id = p_source_id for update;
    if not found then raise exception 'Requisition not found.'; end if;
    if v_status <> 'Pending' then raise exception 'Already reviewed (current status: %).', v_status; end if;
    update public.marketing_requisitions
       set status  = p_decision,
           remarks = case when v_remarks <> '' then v_remarks
                          when p_decision = 'Approved' then 'Approved. Proceed with Inventory checking.'
                          else remarks end
     where id = p_source_id;
  elsif p_source = 'logistics' then
    select status into v_status from public.logistics_requisitions where id = p_source_id::bigint for update;
    if not found then raise exception 'Requisition not found.'; end if;
    if v_status <> 'Pending' then raise exception 'Already reviewed (current status: %).', v_status; end if;
    update public.logistics_requisitions
       set status = p_decision, remarks = v_remarks,
           approved_by = case when p_decision = 'Approved' then auth.uid() else approved_by end
     where id = p_source_id::bigint;
  else
    raise exception 'Unknown requisition source.';
  end if;
end $$;


ALTER FUNCTION "public"."rw_admin_decide"("p_source" "text", "p_source_id" "text", "p_decision" "text", "p_remarks" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_can_view"("p_department" "text", "p_submitted_by" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ select public.rw_is_admin() or public.rw_is_finance()
       or public.rw_is_inventory() or public.rw_is_procurement()
       or p_submitted_by = auth.uid()
       or lower(p_department) = public.rw_dept() $$;


ALTER FUNCTION "public"."rw_can_view"("p_department" "text", "p_submitted_by" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_create_po"("p_pr_id" bigint, "p_supplier_id" bigint DEFAULT NULL::bigint, "p_total" numeric DEFAULT NULL::numeric, "p_expected" "date" DEFAULT NULL::"date") RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare pr public.purchase_requests%rowtype; v_sup bigint; v_total numeric; v_po bigint; v_exp date;
begin
  if auth.uid() is null or not public.rw_is_procurement() then
    raise exception 'Only Procurement can create purchase orders.';
  end if;
  select * into pr from public.purchase_requests where id = p_pr_id for update;
  if not found then raise exception 'Purchase request not found.'; end if;
  if pr.status <> 'Approved' or pr.finance_status <> 'Approved' then raise exception 'This purchase request is not ready for ordering (status: %).', pr.status; end if;

  v_sup := coalesce(p_supplier_id, pr.supplier_id);
  if v_sup is null then raise exception 'Choose a supplier first.'; end if;
  if not exists (select 1 from public.suppliers where id = v_sup and status = 'Active') then
    raise exception 'The selected supplier is not active.';
  end if;
  v_total := coalesce(p_total, pr.est_cost, 0);
  if v_total <= 0 or v_total is distinct from pr.est_cost or v_sup is distinct from pr.supplier_id then raise exception 'Use the positive cost and supplier approved by Finance.'; end if;
  v_exp := coalesce(p_expected, (now() at time zone 'Asia/Manila')::date + 7);

  insert into public.purchase_orders (purchase_request_id, product_sku, supplier_id, item, qty, total, created_by)
  values (pr.id, pr.product_sku, v_sup, pr.item, pr.qty, v_total, auth.uid())
  returning id into v_po;

  insert into public.deliveries (purchase_order_id, supplier_id, items, product_sku, qty, expected_date, status)
  values (v_po, v_sup, pr.item || ' x ' || pr.qty, pr.product_sku, pr.qty, v_exp, 'Pending');

  update public.purchase_requests set status = 'Ordered', supplier_id = v_sup where id = pr.id;
  return v_po;
end $$;


ALTER FUNCTION "public"."rw_create_po"("p_pr_id" bigint, "p_supplier_id" bigint, "p_total" numeric, "p_expected" "date") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_delivery_action"("p_delivery_id" bigint, "p_action" "text", "p_date" "date" DEFAULT NULL::"date", "p_qty" integer DEFAULT NULL::integer) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare d public.deliveries%rowtype; v_today date := (now() at time zone 'Asia/Manila')::date;
begin
  if auth.uid() is null or not (public.rw_dept() = 'logistics') then
    raise exception 'Only Logistics can update delivery schedules.';
  end if;
  select * into d from public.deliveries where id = p_delivery_id for update;
  if not found then raise exception 'Delivery not found.'; end if;

  if p_action = 'schedule' then
    if d.status not in ('Pending','Delayed') then raise exception 'Only pending or delayed deliveries can be scheduled.'; end if;
    update public.deliveries set status = 'Scheduled', expected_date = coalesce(p_date, expected_date) where id = d.id;
    update public.purchase_orders set status = 'Confirmed' where id = d.purchase_order_id and status in ('Sent','Delayed');
  elsif p_action = 'delay' then
    if d.status not in ('Pending','Scheduled') then raise exception 'Only pending or scheduled deliveries can be delayed.'; end if;
    if p_date is null then raise exception 'Enter the new expected date.'; end if;
    update public.deliveries set status = 'Delayed', expected_date = p_date where id = d.id;
    update public.purchase_orders set status = 'Delayed' where id = d.purchase_order_id and status in ('Sent','Confirmed');
  elsif p_action = 'arrive' then
    if d.status not in ('Pending','Scheduled','Delayed') then raise exception 'This delivery has already arrived.'; end if;
    if p_qty is not null and (p_qty < 0 or p_qty > d.qty) then
      raise exception 'Delivered quantity must be between 0 and %.', d.qty;
    end if;
    update public.deliveries
       set status = 'Received', received_date = coalesce(p_date, v_today), received_by = auth.uid(),
           actual_received_qty = coalesce(p_qty, d.qty)
     where id = d.id;
  else
    raise exception 'Unknown delivery action.';
  end if;
end $$;


ALTER FUNCTION "public"."rw_delivery_action"("p_delivery_id" bigint, "p_action" "text", "p_date" "date", "p_qty" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_dept"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ select lower(department) from public.profiles where id = auth.uid() $$;


ALTER FUNCTION "public"."rw_dept"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_finance_decide"("p_pr_id" bigint, "p_decision" "text", "p_remarks" "text" DEFAULT ''::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare pr public.purchase_requests%rowtype; v_rem text := btrim(coalesce(p_remarks, ''));
        v_src text; v_ref text; v_note text;
begin
  if auth.uid() is null or not public.rw_is_finance() then
    raise exception 'Only Finance can validate purchase budgets.'; end if;
  if p_decision not in ('Approved','Rejected') then raise exception 'Decision must be Approved or Rejected.'; end if;
  if p_decision = 'Rejected' and length(v_rem) < 5 then
    raise exception 'Enter a rejection reason (at least 5 characters).'; end if;
  select * into pr from public.purchase_requests where id = p_pr_id for update;
  if not found then raise exception 'Purchase request not found.'; end if;
  if pr.status <> 'Pending' then raise exception 'Already decided (status: %).', pr.status; end if;

  if p_decision = 'Approved' and (coalesce(pr.est_cost,0) <= 0 or pr.supplier_id is null) then raise exception 'Procurement must provide a positive estimated cost and supplier before approval.'; end if;
  perform set_config('rw.finance_ok', 'on', true);
  update public.purchase_requests
     set status = p_decision, finance_status = p_decision, finance_remarks = v_rem,
         finance_by = auth.uid(), finance_at = now(),
         approved_by = case when p_decision = 'Approved' then auth.uid() else approved_by end
   where id = p_pr_id;

  v_src := case when pr.requisition_id is not null then 'marketing'
                when pr.logistics_requisition_id is not null then 'logistics' end;
  v_ref := coalesce(pr.requisition_id, pr.logistics_requisition_id::text);
  if v_src is not null then
    v_note := 'Finance ' || lower(p_decision) || ' the budget for ' || pr.item || ' x' || pr.qty ||
              case when v_rem <> '' then ': ' || v_rem else '' end;
    insert into public.requisition_status_history (workflow_id, from_stage, to_stage, note, changed_by)
    select id, workflow_stage, workflow_stage, v_note, auth.uid()
      from public.requisition_workflow where source_table = v_src and source_id = v_ref;
    if v_src = 'marketing' then
      begin
        perform public.marketing_log(v_ref, 'Finance', v_note,
          v_ref || ': Finance ' || lower(p_decision) || ' the purchase of ' || pr.item,
          'Purchasing', case when p_decision = 'Approved' then 'green' else 'red' end);
      exception when others then null;
      end;
    end if;
  end if;
end $$;


ALTER FUNCTION "public"."rw_finance_decide"("p_pr_id" bigint, "p_decision" "text", "p_remarks" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_force_pending"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is not null and new.status is distinct from 'Pending' then
    raise exception 'New requisitions must start as Pending.';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_force_pending"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_forward_shortage"("p_source" "text", "p_req" "text", "p_item_id" bigint, "p_qty" numeric) RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_status text; v_sku text; v_name text; v_req_qty numeric; v_released numeric;
  v_stock numeric := 0; v_cost numeric := 0; v_psup text; v_incoming numeric; v_max numeric;
  v_sup bigint; v_pr bigint; v_note text;
begin
  if auth.uid() is null or not public.rw_is_inventory() then
    raise exception 'Only Inventory staff can forward shortages to Procurement.';
  end if;
  if p_source not in ('marketing','logistics') then raise exception 'Unknown requisition source.'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Enter a quantity greater than zero.'; end if;

  if p_source = 'marketing' then
    select status into v_status from public.marketing_requisitions where id = p_req for update;
  else
    select status into v_status from public.logistics_requisitions where id = p_req::bigint for update;
  end if;
  if not found then raise exception 'Requisition not found.'; end if;
  if v_status not in ('Approved','Partial') then
    raise exception 'Only Admin-approved requisitions can be forwarded (current status: %).', v_status;
  end if;

  if p_source = 'marketing' then
    select sku, material_name, qty, released into v_sku, v_name, v_req_qty, v_released
      from public.marketing_requisition_items where id = p_item_id and requisition_id = p_req for update;
  else
    select sku, item, qty, released into v_sku, v_name, v_req_qty, v_released
      from public.logistics_requisition_items where id = p_item_id and requisition_id = p_req::bigint for update;
  end if;
  if not found then raise exception 'Item does not belong to this requisition.'; end if;

  v_sku := nullif(v_sku, '');
  if v_sku is not null then
    select qty, unit_cost, supplier into v_stock, v_cost, v_psup from public.inventory_products where sku = v_sku;
    if not found then v_sku := null; v_stock := 0; v_cost := 0; v_psup := null; end if;
  end if;

  v_incoming := public.rw_item_incoming(p_source, p_req, v_sku, v_name);
  v_max := greatest(0, (v_req_qty - v_released) - v_stock - v_incoming);
  if p_qty > v_max then
    raise exception 'Only % can still be forwarded for % (after stock on hand and quantities already on order).', v_max, v_name;
  end if;

  select s.id into v_sup from public.suppliers s
   where s.status = 'Active' and lower(s.name) = lower(coalesce(v_psup, '')) limit 1;

  -- 'Pending': Finance must validate the budget before Procurement can order.
  insert into public.purchase_requests
    (requisition_id, logistics_requisition_id, product_sku, item, qty, supplier_id, est_cost, status, created_by)
  values (case when p_source = 'marketing' then p_req end,
          case when p_source = 'logistics' then p_req::bigint end,
          v_sku, v_name, ceil(p_qty)::int, v_sup, ceil(p_qty) * v_cost, 'Pending', auth.uid())
  returning id into v_pr;

  v_note := 'Shortage forwarded for Finance budget approval: ' || v_name || ' x' || ceil(p_qty)::int;
  perform set_config('rw.note', v_note, true);
  update public.requisition_workflow set workflow_stage = 'Awaiting Procurement'
   where source_table = p_source and source_id = p_req and workflow_stage = 'Inventory Validation';
  if not found then
    insert into public.requisition_status_history(workflow_id, from_stage, to_stage, note)
    select id, workflow_stage, workflow_stage, v_note
      from public.requisition_workflow where source_table = p_source and source_id = p_req;
  end if;

  if p_source = 'marketing' then
    update public.marketing_requisitions set inventory_confirmed = true where id = p_req and not inventory_confirmed;
    perform public.marketing_log(p_req, 'Inventory', v_note,
      p_req || ': shortage of ' || v_name || ' sent for Finance approval', 'Inventory', 'yellow');
  end if;
  return v_pr;
end $$;


ALTER FUNCTION "public"."rw_forward_shortage"("p_source" "text", "p_req" "text", "p_item_id" bigint, "p_qty" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_guard_decision"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if old.status = 'Pending' and new.status is distinct from 'Pending' and not public.rw_is_admin() then
    raise exception 'Only Admin can approve or reject requisitions.';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_guard_decision"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_guard_delivery"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if coalesce(current_setting('rw.delivery_ok', true), '') = 'on' then return new; end if;
  if (new.status is distinct from old.status and new.status in ('Completed','With Issues'))
     or new.accepted_qty  is distinct from old.accepted_qty
     or new.damaged_qty   is distinct from old.damaged_qty
     or new.inspected_at  is distinct from old.inspected_at then
    raise exception 'Deliveries can only be completed through Inventory inspection.';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_guard_delivery"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_guard_po"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v text;
begin
  if auth.uid() is null or current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if new.purchase_request_id is not null then
    select status into v from public.purchase_requests where id = new.purchase_request_id;
    if v is distinct from 'Approved' then
      raise exception 'This purchase request is not approved by Finance (status: %).', coalesce(v, 'missing');
    end if;
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_guard_po"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_guard_pr"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if coalesce(current_setting('rw.finance_ok', true), '') = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    if new.status <> 'Pending' or new.finance_status <> 'Pending' then
      raise exception 'Purchase requests must start as Pending (Finance budget approval).';
    end if;
  else
    if new.finance_status is distinct from old.finance_status then
      raise exception 'Only Finance can change the budget decision.';
    end if;
    if new.status is distinct from old.status and old.status in ('Pending','Rejected') then
      raise exception 'Only Finance can approve or reject purchase requests.';
    end if;
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_guard_pr"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_guard_release"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.uid() is null then return new; end if;
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;
  if new.released is distinct from old.released and coalesce(current_setting('rw.release_ok', true), '') <> 'on' then
    raise exception 'Stock can only be released through the Inventory release function.';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_guard_release"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_inspect_delivery"("p_delivery_id" bigint, "p_received" integer, "p_damaged" integer, "p_notes" "text" DEFAULT ''::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  d public.deliveries%rowtype; v_acc int; v_missing int; v_issue boolean; v_supplier text;
  v_notes text := btrim(coalesce(p_notes, '')); v_text text; v_req text; v_item text;
begin
  if auth.uid() is null or not public.rw_is_inventory() then
    raise exception 'Only Inventory staff can inspect deliveries.';
  end if;
  select * into d from public.deliveries where id = p_delivery_id for update;
  if not found then raise exception 'Delivery not found.'; end if;
  if d.status <> 'Received' or d.inspected_at is not null then
    raise exception 'This delivery is not waiting for inspection (status: %).', d.status;
  end if;
  if p_received is null or p_received < 0 or p_received > d.qty then
    raise exception 'Received quantity must be between 0 and %.', d.qty;
  end if;
  if p_damaged is null or p_damaged < 0 or p_damaged > p_received then
    raise exception 'Damaged quantity cannot be more than the received quantity.';
  end if;

  v_acc := p_received - p_damaged;
  v_missing := d.qty - p_received;
  v_issue := (p_damaged > 0 or v_missing > 0);
  if v_issue and length(v_notes) < 3 then raise exception 'Add inspection notes for damaged or missing items.'; end if;
  if v_acc > 0 and coalesce(d.product_sku, '') = '' then
    raise exception 'This delivery has no product SKU, so stock cannot be updated. Ask Procurement to correct the purchase order.';
  end if;

  perform set_config('rw.delivery_ok', 'on', true);
  select name into v_supplier from public.suppliers where id = d.supplier_id;

  if v_acc > 0 then   -- inventory_apply_movement() adds the stock (once, here only)
    insert into public.inventory_movements (type, sku, qty, party, reason, reference, notes)
    values ('in', d.product_sku, v_acc, coalesce(v_supplier, ''), 'Delivery', d.code,
            'Accepted ' || v_acc || ' of ' || d.qty || ' ordered');
  end if;

  update public.deliveries
     set actual_received_qty = p_received, accepted_qty = v_acc, damaged_qty = p_damaged, missing_qty = v_missing,
         inspection_notes = nullif(v_notes, ''), inspected_by = auth.uid(), inspected_at = now(),
         status = case when v_issue then 'With Issues' else 'Completed' end
   where id = d.id;

  if v_issue then
    v_text := concat_ws(' - ',
      case when v_missing   > 0 then v_missing   || ' missing' end,
      case when p_damaged   > 0 then p_damaged   || ' damaged' end, nullif(v_notes, ''));
    insert into public.delivery_discrepancies (delivery_id, issue, reported_by) values (d.id, v_text, auth.uid());
  end if;

  perform public.rw_refresh_po_status(d.purchase_order_id);

  -- tell Marketing when its materials arrive (best effort)
  begin
    select pr.requisition_id, pr.item into v_req, v_item
      from public.purchase_orders po join public.purchase_requests pr on pr.id = po.purchase_request_id
     where po.id = d.purchase_order_id;
    if v_req is not null and v_acc > 0 then
      perform public.marketing_log(v_req, 'Inventory', 'Delivery received: ' || v_acc || ' ' || v_item || ' added to stock',
        v_req || ': ' || v_acc || ' ' || v_item || ' received and added to stock', 'Inventory', 'green');
    end if;
  exception when others then null;
  end;

  return jsonb_build_object('accepted', v_acc, 'damaged', p_damaged, 'missing', v_missing,
                            'status', case when v_issue then 'With Issues' else 'Completed' end);
end $$;


ALTER FUNCTION "public"."rw_inspect_delivery"("p_delivery_id" bigint, "p_received" integer, "p_damaged" integer, "p_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_inventory_confirm"("p_req" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  select id, status, inventory_confirmed into r
    from public.marketing_requisitions where id = p_req for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if r.status not in ('Approved', 'Partial') then raise exception 'This requisition is not open.'; end if;
  if r.inventory_confirmed then raise exception 'Availability is already confirmed.'; end if;

  update public.marketing_requisitions set inventory_confirmed = true where id = p_req;
  delete from public.inventory_requisition_checks where requisition_id = p_req;
end;
$$;


ALTER FUNCTION "public"."rw_inventory_confirm"("p_req" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_is_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'admin', false) $$;


ALTER FUNCTION "public"."rw_is_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_is_finance"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'finance', false) $$;


ALTER FUNCTION "public"."rw_is_finance"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_is_inventory"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'inventory', false) $$;


ALTER FUNCTION "public"."rw_is_inventory"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_is_procurement"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT coalesce(public.current_department() = 'procurement', false) $$;


ALTER FUNCTION "public"."rw_is_procurement"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_item_incoming"("p_source" "text", "p_req" "text", "p_sku" "text", "p_name" "text") RETURNS numeric
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(sum(greatest(0, pr.qty - coalesce(acc.accepted, 0))), 0)
  from public.purchase_requests pr
  left join lateral (
    select sum(d.accepted_qty) as accepted
    from public.purchase_orders po join public.deliveries d on d.purchase_order_id = po.id
    where po.purchase_request_id = pr.id) acc on true
  where pr.status in ('Pending','Approved','Ordered')
    and ((p_source = 'marketing' and pr.requisition_id = p_req)
      or (p_source = 'logistics' and pr.logistics_requisition_id::text = p_req))
    and ((coalesce(p_sku,'') <> '' and pr.product_sku = p_sku)
      or (coalesce(p_sku,'') =  '' and pr.item = p_name))
    and (pr.status <> 'Ordered'
         or exists (select 1 from public.purchase_orders po join public.deliveries d on d.purchase_order_id = po.id
                     where po.purchase_request_id = pr.id
                       and d.status in ('Pending','Scheduled','Delayed','Received','With Issues')));
$$;


ALTER FUNCTION "public"."rw_item_incoming"("p_source" "text", "p_req" "text", "p_sku" "text", "p_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_log_stage"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_note text := coalesce(nullif(current_setting('rw.note', true), ''), coalesce(new.admin_remarks, ''));
begin
  if tg_op = 'INSERT' then
    insert into public.requisition_status_history(workflow_id, from_stage, to_stage, note)
    values (new.id, null, new.workflow_stage, 'Created');
  elsif new.workflow_stage is distinct from old.workflow_stage then
    insert into public.requisition_status_history(workflow_id, from_stage, to_stage, note)
    values (new.id, old.workflow_stage, new.workflow_stage, v_note);
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."rw_log_stage"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_logistics_after_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_dept text;
begin
  select department into v_dept from public.profiles where id = new.created_by;
  insert into public.requisition_workflow(source_table, source_id, reference, department, submitted_by)
  values ('logistics', new.id::text, coalesce(new.code, new.id::text), coalesce(v_dept,'Logistics'), new.created_by)
  on conflict (source_table, source_id) do nothing;
  return new;
exception when others then
  raise warning 'rw_logistics_after_insert failed: %', sqlerrm;
  return new;
end $$;


ALTER FUNCTION "public"."rw_logistics_after_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_mark_overdue_deliveries"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_n integer; v_today date := (now() at time zone 'Asia/Manila')::date;
begin
  if auth.uid() is null then return 0; end if;
  with moved as (
    update public.deliveries set status = 'Delayed'
     where status in ('Pending','Scheduled') and received_date is null and expected_date < v_today
    returning purchase_order_id)
  update public.purchase_orders po set status = 'Delayed'
   where po.id in (select purchase_order_id from moved) and po.status in ('Sent','Confirmed');
  get diagnostics v_n = row_count;
  return v_n;
end $$;


ALTER FUNCTION "public"."rw_mark_overdue_deliveries"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_marketing_after_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_dept text;
begin
  select department into v_dept from public.profiles where id = new.created_by;
  insert into public.requisition_workflow(source_table, source_id, reference, department, submitted_by)
  values ('marketing', new.id, new.id, coalesce(v_dept,'Marketing'), new.created_by)
  on conflict (source_table, source_id) do nothing;
  return new;
exception when others then
  raise warning 'rw_marketing_after_insert failed: %', sqlerrm;
  return new;
end $$;


ALTER FUNCTION "public"."rw_marketing_after_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_refresh_po_status"("p_po" bigint) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  -- A purchase order is 'Received' once none of its deliveries is still open.
  if not exists (select 1 from public.deliveries where purchase_order_id = p_po
                  and status in ('Pending','Scheduled','Delayed','Received','With Issues')) then
    update public.purchase_orders set status = 'Received' where id = p_po and status not in ('Cancelled','Received');
  end if;
end $$;


ALTER FUNCTION "public"."rw_refresh_po_status"("p_po" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_release_items"("p_req" "text", "p_lines" "jsonb", "p_request_key" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  r record; it record; l jsonb; v_qty numeric; v_done boolean; v_status text;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  perform set_config('pynx.inventory_release', 'on', true);
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Enter a quantity to release.';
  end if;

  select id, status, inventory_confirmed into r
    from public.marketing_requisitions where id = p_req for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if not r.inventory_confirmed or r.status not in ('Approved', 'Partial') then
    raise exception 'Confirm availability before releasing.';
  end if;

  insert into public.inventory_release_keys (request_key, requisition_id)
  values (coalesce(nullif(p_request_key, ''), gen_random_uuid()::text), p_req)
  on conflict do nothing;
  if not found then return jsonb_build_object('duplicate', true); end if;

  for l in select * from jsonb_array_elements(p_lines) loop
    v_qty := (l->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'Enter a quantity greater than zero.'; end if;

    select * into it from public.marketing_requisition_items
     where id = (l->>'item_id')::bigint and requisition_id = p_req for update;
    if not found then raise exception 'Material not found in this requisition.'; end if;
    if v_qty > it.qty - it.released then
      raise exception '%: only % left to release.', it.material_name, it.qty - it.released;
    end if;
    if coalesce(it.sku, '') = '' or not exists (select 1 from public.inventory_products where sku = it.sku) then
      raise exception '% is not registered in Products.', it.material_name;
    end if;

    insert into public.inventory_movements (type, sku, qty, party, reason, reference)
    values ('out', it.sku, v_qty, 'Marketing & Design', 'Requisition Release', p_req);

    update public.marketing_requisition_items set released = released + v_qty where id = it.id;
  end loop;

  select not exists (select 1 from public.marketing_requisition_items
                      where requisition_id = p_req and released < qty) into v_done;
  v_status := case when v_done then 'Completed' else 'Partial' end;
  update public.marketing_requisitions set status = v_status where id = p_req;

  return jsonb_build_object('duplicate', false, 'status', v_status);
end;
$$;


ALTER FUNCTION "public"."rw_release_items"("p_req" "text", "p_lines" "jsonb", "p_request_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_release_logistics"("p_req" bigint, "p_lines" "jsonb", "p_request_key" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r record; it record; l jsonb; v_qty numeric; v_done boolean; v_status text;
begin
  if not public.is_inventory_staff() then raise exception 'Only Inventory or Admin can do this.'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Enter a quantity to release.';
  end if;

  select id, code, status into r from public.logistics_requisitions where id = p_req for update;
  if not found then raise exception 'Requisition not found.'; end if;
  if r.status not in ('Approved', 'Partial') then raise exception 'This requisition is not open.'; end if;

  insert into public.inventory_release_keys (request_key, requisition_id)
  values (coalesce(nullif(p_request_key, ''), gen_random_uuid()::text), p_req::text)
  on conflict do nothing;
  if not found then return jsonb_build_object('duplicate', true); end if;

  for l in select * from jsonb_array_elements(p_lines) loop
    v_qty := (l->>'qty')::numeric;
    if v_qty is null or v_qty <= 0 then raise exception 'Enter a quantity greater than zero.'; end if;

    select * into it from public.logistics_requisition_items
     where id = (l->>'item_id')::bigint and requisition_id = p_req for update;
    if not found then raise exception 'Item not found in this requisition.'; end if;
    if v_qty > it.qty - it.released then
      raise exception '%: only % left to release.', it.item, it.qty - it.released;
    end if;
    if coalesce(it.sku, '') = '' then raise exception '% is not registered in Products.', it.item; end if;

    insert into public.inventory_movements (type, sku, qty, party, reason, reference)
    values ('out', it.sku, v_qty, 'Logistics', 'Requisition Release', coalesce(r.code, p_req::text));

    update public.logistics_requisition_items set released = released + v_qty where id = it.id;
  end loop;

  select not exists (select 1 from public.logistics_requisition_items
                      where requisition_id = p_req and released < qty) into v_done;
  v_status := case when v_done then 'Completed' else 'Partial' end;
  update public.logistics_requisitions set status = v_status where id = p_req;

  return jsonb_build_object('duplicate', false, 'status', v_status);
end;
$$;


ALTER FUNCTION "public"."rw_release_logistics"("p_req" bigint, "p_lines" "jsonb", "p_request_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_requisition_supply"("p_source" "text", "p_req" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v jsonb;
begin
  if not (public.rw_is_inventory() or public.rw_is_admin() or public.rw_is_procurement()) then
    raise exception 'Not allowed.';
  end if;
  if p_source = 'marketing' then
    select coalesce(jsonb_agg(jsonb_build_object('item_id', t.id, 'on_hand', t.on_hand, 'incoming', t.incoming,
             'forwardable', greatest(0, t.remaining - t.on_hand - t.incoming)) order by t.id), '[]'::jsonb)
      into v
      from (select i.id, (i.qty - i.released) as remaining,
                   coalesce((select pp.qty from public.inventory_products pp where pp.sku = i.sku), 0) as on_hand,
                   public.rw_item_incoming('marketing', p_req, i.sku, i.material_name) as incoming
              from public.marketing_requisition_items i where i.requisition_id = p_req) t;
  elsif p_source = 'logistics' then
    select coalesce(jsonb_agg(jsonb_build_object('item_id', t.id, 'on_hand', t.on_hand, 'incoming', t.incoming,
             'forwardable', greatest(0, t.remaining - t.on_hand - t.incoming)) order by t.id), '[]'::jsonb)
      into v
      from (select i.id, (i.qty - i.released) as remaining,
                   coalesce((select pp.qty from public.inventory_products pp where pp.sku = i.sku), 0) as on_hand,
                   public.rw_item_incoming('logistics', p_req, i.sku, i.item) as incoming
              from public.logistics_requisition_items i where i.requisition_id = p_req::bigint) t;
  else
    raise exception 'Unknown requisition source.';
  end if;
  return v;
end $$;


ALTER FUNCTION "public"."rw_requisition_supply"("p_source" "text", "p_req" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_requisition_timeline"("p_workflow_id" bigint) RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare w public.requisition_workflow%rowtype;
begin
  select * into w from public.requisition_workflow where id = p_workflow_id;
  if not found or not public.rw_can_view(w.department, w.submitted_by) then
    raise exception 'Requisition not found.';
  end if;
  return jsonb_build_object(
    'approvals', (select coalesce(jsonb_agg(jsonb_build_object(
        'decision', a.decision, 'remarks', a.remarks,
        'by', coalesce(p.username, 'system'), 'at', a.decided_at) order by a.decided_at), '[]'::jsonb)
      from public.requisition_approvals a left join public.profiles p on p.id = a.decided_by
      where a.workflow_id = w.id),
    'history', (select coalesce(jsonb_agg(jsonb_build_object(
        'from', h.from_stage, 'to', h.to_stage, 'note', h.note,
        'by', coalesce(p.username, 'system'), 'at', h.created_at) order by h.id), '[]'::jsonb)
      from public.requisition_status_history h left join public.profiles p on p.id = h.changed_by
      where h.workflow_id = w.id));
end $$;


ALTER FUNCTION "public"."rw_requisition_timeline"("p_workflow_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_resolve_discrepancy"("p_id" bigint, "p_resolution" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare x public.delivery_discrepancies%rowtype; d public.deliveries%rowtype; v_out int;
begin
  if auth.uid() is null or not public.rw_is_procurement() then
    raise exception 'Only Procurement can resolve supplier discrepancies.';
  end if;
  if p_resolution not in ('Replacement','Refund','Credit note') then raise exception 'Choose a valid resolution.'; end if;
  select * into x from public.delivery_discrepancies where id = p_id for update;
  if not found then raise exception 'Discrepancy not found.'; end if;
  if x.status <> 'Open' then raise exception 'This discrepancy is already resolved.'; end if;
  select * into d from public.deliveries where id = x.delivery_id for update;

  perform set_config('rw.delivery_ok', 'on', true);
  update public.delivery_discrepancies
     set status = 'Resolved', resolution = p_resolution, resolved_by = auth.uid(), resolved_at = now()
   where id = p_id;

  -- close the delivery only after Inventory inspected it and no other issue is open
  if d.inspected_at is not null and d.status = 'With Issues'
     and not exists (select 1 from public.delivery_discrepancies where delivery_id = d.id and status = 'Open') then
    update public.deliveries set status = 'Completed' where id = d.id;
    v_out := greatest(0, d.qty - coalesce(d.accepted_qty, 0));
    if p_resolution = 'Replacement' and v_out > 0 then
      insert into public.deliveries (purchase_order_id, supplier_id, items, product_sku, qty, expected_date, status)
      values (d.purchase_order_id, d.supplier_id, split_part(coalesce(d.items, ''), ' x ', 1) || ' x ' || v_out,
              d.product_sku, v_out, (now() at time zone 'Asia/Manila')::date + 7, 'Pending');
    end if;
    perform public.rw_refresh_po_status(d.purchase_order_id);
  end if;
end $$;


ALTER FUNCTION "public"."rw_resolve_discrepancy"("p_id" bigint, "p_resolution" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_sync_status"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_src text; v_id text; v_stage text; v_remarks text := '';
  v_decider uuid; v_wf_id bigint; v_decision boolean;
begin
  if new.status is not distinct from old.status then return new; end if;
  if current_setting('pynx.seeding', true) = 'on' then return new; end if;

  if tg_table_name = 'marketing_requisitions' then
    v_src := 'marketing'; v_id := new.id; v_remarks := coalesce(new.remarks, '');
    v_decider := auth.uid();
  else
    v_src := 'logistics'; v_id := new.id::text; v_remarks := coalesce(new.remarks, '');
    v_decider := coalesce(new.approved_by, auth.uid());
  end if;
  v_stage := case new.status
      when 'Pending'   then 'Admin Review'
      when 'Approved'   then 'Inventory Validation'
      when 'Partial'    then 'Partially Released'
      when 'Rejected'   then 'Rejected'
      when 'Completed'  then 'Completed' end;
  if v_stage is null then return new; end if;

  select id into v_wf_id from public.requisition_workflow where source_table = v_src and source_id = v_id;
  if v_wf_id is null then return new; end if;

  v_decision := (old.status = 'Pending' and new.status in ('Approved','Rejected'));
  if v_decision then
    v_remarks := coalesce(nullif(current_setting('rw.remarks', true), ''), v_remarks);
    insert into public.requisition_approvals(workflow_id, decision, remarks, decided_by)
    values (v_wf_id, new.status, v_remarks, v_decider);
  end if;

  update public.requisition_workflow
     set workflow_stage = v_stage,
         reviewed_by    = case when v_decision then v_decider else reviewed_by end,
         reviewed_at    = case when v_decision then now()     else reviewed_at end,
         admin_remarks  = case when v_decision then v_remarks else admin_remarks end
   where id = v_wf_id;
  return new;
exception when others then
  raise warning 'rw_sync_status failed: %', sqlerrm;
  return new;
end $$;


ALTER FUNCTION "public"."rw_sync_status"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rw_touch"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$ begin new.updated_at := now(); return new; end $$;


ALTER FUNCTION "public"."rw_touch"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_code"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
declare n bigint;
begin
  if new.code is null then
    n := nextval(tg_argv[1]);
    new.code := tg_argv[0] || '-'
      || case when tg_argv[2] = 'year' then to_char(now(), 'YYYY') || '-' else '' end
      || lpad(n::text, 3, '0');
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."set_code"() OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."del_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."del_seq" OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."deliveries" (
    "id" bigint NOT NULL,
    "code" "text",
    "purchase_order_id" bigint NOT NULL,
    "supplier_id" bigint,
    "items" "text",
    "product_sku" "text",
    "qty" integer,
    "expected_date" "date",
    "received_date" "date",
    "received_by" "uuid",
    "status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "actual_received_qty" integer,
    "accepted_qty" integer,
    "damaged_qty" integer,
    "missing_qty" integer,
    "inspection_notes" "text",
    "inspected_by" "uuid",
    "inspected_at" timestamp with time zone,
    CONSTRAINT "deliveries_status_check" CHECK (("status" = ANY (ARRAY['Pending'::"text", 'Scheduled'::"text", 'Delayed'::"text", 'Received'::"text", 'Completed'::"text", 'With Issues'::"text"])))
);


ALTER TABLE "public"."deliveries" OWNER TO "postgres";


ALTER TABLE "public"."deliveries" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."deliveries_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."delivery_discrepancies" (
    "id" bigint NOT NULL,
    "code" "text",
    "delivery_id" bigint NOT NULL,
    "issue" "text" NOT NULL,
    "status" "text" DEFAULT 'Open'::"text" NOT NULL,
    "resolution" "text",
    "reported_by" "uuid",
    "resolved_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "resolved_at" timestamp with time zone,
    CONSTRAINT "delivery_discrepancies_resolution_check" CHECK (("resolution" = ANY (ARRAY['Replacement'::"text", 'Refund'::"text", 'Credit note'::"text"]))),
    CONSTRAINT "delivery_discrepancies_status_check" CHECK (("status" = ANY (ARRAY['Open'::"text", 'Resolved'::"text"])))
);


ALTER TABLE "public"."delivery_discrepancies" OWNER TO "postgres";


ALTER TABLE "public"."delivery_discrepancies" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."delivery_discrepancies_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."department_budgets" (
    "id" bigint NOT NULL,
    "department" "text" NOT NULL,
    "period_start" "date" NOT NULL,
    "period_end" "date" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "notes" "text" DEFAULT ''::"text" NOT NULL,
    "created_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "ck_budget_period" CHECK (("period_end" >= "period_start")),
    CONSTRAINT "department_budgets_amount_check" CHECK (("amount" >= (0)::numeric)),
    CONSTRAINT "department_budgets_department_check" CHECK (("department" = ANY (ARRAY['Admin'::"text", 'Finance'::"text", 'Marketing'::"text", 'Procurement'::"text", 'Inventory'::"text", 'Logistics'::"text"])))
);


ALTER TABLE "public"."department_budgets" OWNER TO "postgres";


ALTER TABLE "public"."department_budgets" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."department_budgets_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."dsc_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."dsc_seq" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."exp_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."exp_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."expenses" (
    "id" bigint NOT NULL,
    "code" "text",
    "department" "text" NOT NULL,
    "category" "text" NOT NULL,
    "description" "text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "expense_date" "date" DEFAULT (("now"() AT TIME ZONE 'Asia/Manila'::"text"))::"date" NOT NULL,
    "payment_status" "text" DEFAULT 'Unpaid'::"text" NOT NULL,
    "purchase_order_id" bigint,
    "recorded_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "expenses_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "expenses_department_check" CHECK (("department" = ANY (ARRAY['Admin'::"text", 'Finance'::"text", 'Marketing'::"text", 'Procurement'::"text", 'Inventory'::"text", 'Logistics'::"text"]))),
    CONSTRAINT "expenses_payment_status_check" CHECK (("payment_status" = ANY (ARRAY['Unpaid'::"text", 'Paid'::"text"])))
);


ALTER TABLE "public"."expenses" OWNER TO "postgres";


ALTER TABLE "public"."expenses" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."expenses_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."inventory_in_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."inventory_in_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_movements" (
    "id" bigint NOT NULL,
    "ref_no" "text",
    "type" "text" NOT NULL,
    "sku" "text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "movement_date" "date" DEFAULT (("now"() AT TIME ZONE 'Asia/Manila'::"text"))::"date" NOT NULL,
    "party" "text" DEFAULT ''::"text" NOT NULL,
    "reason" "text" DEFAULT ''::"text" NOT NULL,
    "reference" "text" DEFAULT ''::"text" NOT NULL,
    "notes" "text" DEFAULT ''::"text" NOT NULL,
    "created_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "inventory_movements_qty_check" CHECK (("qty" > (0)::numeric)),
    CONSTRAINT "inventory_movements_type_check" CHECK (("type" = ANY (ARRAY['in'::"text", 'out'::"text"])))
);


ALTER TABLE "public"."inventory_movements" OWNER TO "postgres";


ALTER TABLE "public"."inventory_movements" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."inventory_movements_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."inventory_out_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."inventory_out_seq" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."inventory_pr_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."inventory_pr_seq" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."inventory_product_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."inventory_product_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_products" (
    "sku" "text" NOT NULL,
    "name" "text" NOT NULL,
    "supplier" "text" DEFAULT 'House of Fabrics'::"text" NOT NULL,
    "category" "text" NOT NULL,
    "location" "text" DEFAULT ''::"text" NOT NULL,
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "qty" numeric(14,3) DEFAULT 0 NOT NULL,
    "min_level" numeric(14,3) DEFAULT 0 NOT NULL,
    "unit_cost" numeric(12,2) DEFAULT 0 NOT NULL,
    "archived" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "inv_products_category_chk" CHECK (("category" = ANY (ARRAY['Bikini'::"text", 'Cap'::"text"]))),
    CONSTRAINT "inv_products_supplier_chk" CHECK (("supplier" = 'House of Fabrics'::"text")),
    CONSTRAINT "inventory_products_min_level_check" CHECK (("min_level" >= (0)::numeric)),
    CONSTRAINT "inventory_products_qty_check" CHECK (("qty" >= (0)::numeric)),
    CONSTRAINT "inventory_products_unit_cost_check" CHECK (("unit_cost" >= (0)::numeric))
);


ALTER TABLE "public"."inventory_products" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_purchase_requests" (
    "id" bigint NOT NULL,
    "code" "text",
    "sku" "text",
    "item_name" "text" NOT NULL,
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "source" "text" NOT NULL,
    "origin_department" "text" DEFAULT 'Inventory'::"text" NOT NULL,
    "requisition_id" "text",
    "admin_status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "inventory_decision" "text",
    "status" "text" DEFAULT 'Pending Admin'::"text" NOT NULL,
    "notes" "text" DEFAULT ''::"text" NOT NULL,
    "admin_note" "text" DEFAULT ''::"text" NOT NULL,
    "delivered_qty" numeric(14,3),
    "requested_by" "uuid" DEFAULT "auth"."uid"(),
    "admin_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "admin_at" timestamp with time zone,
    "ordered_at" timestamp with time zone,
    "delivered_at" timestamp with time zone,
    "stocked_at" timestamp with time zone,
    "created_by" "uuid" DEFAULT "auth"."uid"(),
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "design_id" "text",
    "po_code" "text",
    "delivery_code" "text",
    "expected_date" "date",
    "purchase_request_id" bigint,
    CONSTRAINT "inv_pr_admin_chk" CHECK (("admin_status" = ANY (ARRAY['Pending'::"text", 'Approved'::"text", 'Rejected'::"text"]))),
    CONSTRAINT "inv_pr_decision_chk" CHECK ((("inventory_decision" IS NULL) OR ("inventory_decision" = ANY (ARRAY['Accepted'::"text", 'Rejected'::"text"])))),
    CONSTRAINT "inv_pr_qty_chk" CHECK (("qty" > (0)::numeric)),
    CONSTRAINT "inv_pr_source_chk" CHECK (("source" = ANY (ARRAY['inventory'::"text", 'requisition'::"text", 'design'::"text"]))),
    CONSTRAINT "inv_pr_status_chk" CHECK (("status" = ANY (ARRAY['Pending Admin'::"text", 'With Purchasing'::"text", 'Ordered'::"text", 'Delivered'::"text", 'Stocked'::"text", 'Rejected'::"text", 'Cancelled'::"text"])))
);


ALTER TABLE "public"."inventory_purchase_requests" OWNER TO "postgres";


ALTER TABLE "public"."inventory_purchase_requests" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."inventory_purchase_requests_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."inventory_purchase_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."inventory_purchase_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_release_keys" (
    "request_key" "text" NOT NULL,
    "requisition_id" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."inventory_release_keys" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_requisition_checks" (
    "requisition_id" "text" NOT NULL,
    "decision" "text" DEFAULT 'Declined'::"text" NOT NULL,
    "reason" "text" DEFAULT ''::"text" NOT NULL,
    "decided_by" "uuid" DEFAULT "auth"."uid"(),
    "decided_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "inventory_requisition_checks_decision_check" CHECK (("decision" = 'Declined'::"text"))
);


ALTER TABLE "public"."inventory_requisition_checks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."logistics_requisition_items" (
    "id" bigint NOT NULL,
    "requisition_id" bigint NOT NULL,
    "item" "text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "sku" "text",
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "released" numeric(14,3) DEFAULT 0 NOT NULL,
    CONSTRAINT "logistics_requisition_items_qty_check" CHECK (("qty" > (0)::numeric))
);


ALTER TABLE "public"."logistics_requisition_items" OWNER TO "postgres";


ALTER TABLE "public"."logistics_requisition_items" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."logistics_requisition_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."logistics_requisitions" (
    "id" bigint NOT NULL,
    "code" "text",
    "item" "text" NOT NULL,
    "qty" integer NOT NULL,
    "reason" "text",
    "needed_by" "date",
    "status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "created_by" "uuid",
    "approved_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "purpose" "text",
    "remarks" "text" DEFAULT ''::"text" NOT NULL,
    CONSTRAINT "logistics_requisitions_qty_check" CHECK (("qty" > 0)),
    CONSTRAINT "logistics_requisitions_status_check" CHECK (("status" = ANY (ARRAY['Pending'::"text", 'Approved'::"text", 'Partial'::"text", 'Rejected'::"text", 'Completed'::"text"])))
);


ALTER TABLE "public"."logistics_requisitions" OWNER TO "postgres";


ALTER TABLE "public"."logistics_requisitions" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."logistics_requisitions_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."lrq_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."lrq_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_design_files" (
    "id" bigint NOT NULL,
    "design_id" "text" NOT NULL,
    "file_name" "text" NOT NULL,
    "file_size" bigint DEFAULT 0 NOT NULL,
    "file_type" "text" DEFAULT ''::"text" NOT NULL,
    "storage_path" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."marketing_design_files" OWNER TO "postgres";


ALTER TABLE "public"."marketing_design_files" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."marketing_design_files_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."marketing_design_materials" (
    "id" bigint NOT NULL,
    "design_id" "text" NOT NULL,
    "sku" "text" DEFAULT ''::"text" NOT NULL,
    "material_name" "text" NOT NULL,
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    CONSTRAINT "marketing_design_materials_qty_check" CHECK (("qty" > (0)::numeric))
);


ALTER TABLE "public"."marketing_design_materials" OWNER TO "postgres";


ALTER TABLE "public"."marketing_design_materials" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."marketing_design_materials_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."marketing_design_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."marketing_design_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_designs" (
    "id" "text" NOT NULL,
    "name" "text" NOT NULL,
    "category" "text" NOT NULL,
    "status" "text" DEFAULT 'Ongoing'::"text" NOT NULL,
    "progress" integer DEFAULT 0 NOT NULL,
    "description" "text" DEFAULT ''::"text" NOT NULL,
    "requirements" "text" DEFAULT ''::"text" NOT NULL,
    "cover_path" "text",
    "created_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "returned" boolean DEFAULT false NOT NULL,
    "admin_remarks" "text" DEFAULT ''::"text" NOT NULL,
    "inventory_check" "text" DEFAULT 'Waiting'::"text" NOT NULL,
    "sent_to_purchasing" boolean DEFAULT false NOT NULL,
    "submitted_from" "text" DEFAULT 'Marketing Department'::"text" NOT NULL,
    CONSTRAINT "marketing_designs_progress_check" CHECK ((("progress" >= 0) AND ("progress" <= 100))),
    CONSTRAINT "mkt_designs_category_chk" CHECK (("category" = ANY (ARRAY['Bikini'::"text", 'Cap'::"text"]))),
    CONSTRAINT "mkt_designs_inv_chk" CHECK (("inventory_check" = ANY (ARRAY['Waiting'::"text", 'Available'::"text", 'Unavailable'::"text"]))),
    CONSTRAINT "mkt_designs_status_chk" CHECK (("status" = ANY (ARRAY['Ongoing'::"text", 'Approved'::"text", 'Completed'::"text"])))
);


ALTER TABLE "public"."marketing_designs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_notifications" (
    "id" bigint NOT NULL,
    "message" "text" NOT NULL,
    "source" "text" NOT NULL,
    "tone" "text" DEFAULT 'blue'::"text" NOT NULL,
    "kind" "text" DEFAULT 'requisition'::"text" NOT NULL,
    "req_id" "text",
    "is_read" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "design_id" "text",
    "ref_sku" "text",
    CONSTRAINT "marketing_notifications_tone_check" CHECK (("tone" = ANY (ARRAY['blue'::"text", 'green'::"text", 'yellow'::"text", 'red'::"text"])))
);


ALTER TABLE "public"."marketing_notifications" OWNER TO "postgres";


ALTER TABLE "public"."marketing_notifications" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."marketing_notifications_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."marketing_req_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."marketing_req_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_requisition_events" (
    "id" bigint NOT NULL,
    "requisition_id" "text" NOT NULL,
    "by_dept" "text" NOT NULL,
    "message" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."marketing_requisition_events" OWNER TO "postgres";


ALTER TABLE "public"."marketing_requisition_events" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."marketing_requisition_events_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."marketing_requisition_items" (
    "id" bigint NOT NULL,
    "requisition_id" "text" NOT NULL,
    "sku" "text" DEFAULT ''::"text" NOT NULL,
    "material_name" "text" NOT NULL,
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "released" numeric(14,3) DEFAULT 0 NOT NULL,
    CONSTRAINT "marketing_requisition_items_qty_check" CHECK (("qty" > (0)::numeric)),
    CONSTRAINT "marketing_requisition_items_released_check" CHECK (("released" >= (0)::numeric))
);


ALTER TABLE "public"."marketing_requisition_items" OWNER TO "postgres";


ALTER TABLE "public"."marketing_requisition_items" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."marketing_requisition_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."marketing_requisitions" (
    "id" "text" NOT NULL,
    "project" "text" NOT NULL,
    "reason" "text" NOT NULL,
    "needed_by" "date" NOT NULL,
    "status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "remarks" "text" DEFAULT ''::"text" NOT NULL,
    "inventory_confirmed" boolean DEFAULT false NOT NULL,
    "created_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "marketing_requisitions_status_check" CHECK (("status" = ANY (ARRAY['Pending'::"text", 'Approved'::"text", 'Partial'::"text", 'Rejected'::"text", 'Completed'::"text"])))
);


ALTER TABLE "public"."marketing_requisitions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_settings" (
    "user_id" "uuid" DEFAULT "auth"."uid"() NOT NULL,
    "project_notifications" boolean DEFAULT true NOT NULL
);


ALTER TABLE "public"."marketing_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."marketing_stock_alerts" (
    "sku" "text" NOT NULL,
    "alerted_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."marketing_stock_alerts" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."po_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."po_seq" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."pr_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."pr_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."procurement_preparation_history" (
    "id" bigint NOT NULL,
    "purchase_request_id" bigint NOT NULL,
    "action" "text" NOT NULL,
    "details" "jsonb" NOT NULL,
    "actor" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."procurement_preparation_history" OWNER TO "postgres";


ALTER TABLE "public"."procurement_preparation_history" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."procurement_preparation_history_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "username" character varying(50) NOT NULL,
    "department" character varying(100) NOT NULL,
    "role" character varying(50) NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."purchase_orders" (
    "id" bigint NOT NULL,
    "code" "text",
    "purchase_request_id" bigint,
    "product_sku" "text",
    "supplier_id" bigint NOT NULL,
    "item" "text" NOT NULL,
    "qty" integer NOT NULL,
    "total" numeric(12,2) DEFAULT 0 NOT NULL,
    "order_date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "status" "text" DEFAULT 'Sent'::"text" NOT NULL,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "purchase_orders_qty_check" CHECK (("qty" > 0)),
    CONSTRAINT "purchase_orders_status_check" CHECK (("status" = ANY (ARRAY['Sent'::"text", 'Confirmed'::"text", 'Delayed'::"text", 'Received'::"text", 'Cancelled'::"text"])))
);


ALTER TABLE "public"."purchase_orders" OWNER TO "postgres";


ALTER TABLE "public"."purchase_orders" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."purchase_orders_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."purchase_requests" (
    "id" bigint NOT NULL,
    "code" "text",
    "requisition_id" "text",
    "product_sku" "text",
    "item" "text" NOT NULL,
    "qty" integer NOT NULL,
    "supplier_id" bigint,
    "est_cost" numeric(12,2) DEFAULT 0 NOT NULL,
    "status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "created_by" "uuid",
    "approved_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "logistics_requisition_id" bigint,
    "inventory_request_id" bigint,
    "finance_status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "finance_remarks" "text" DEFAULT ''::"text" NOT NULL,
    "finance_by" "uuid",
    "finance_at" timestamp with time zone,
    "procurement_submitted_at" timestamp with time zone,
    "procurement_prepared_by" "uuid",
    "procurement_expected_date" "date",
    "procurement_notes" "text",
    CONSTRAINT "ck_pr_one_requisition_source" CHECK ((("requisition_id" IS NULL) OR ("logistics_requisition_id" IS NULL))),
    CONSTRAINT "purchase_requests_finance_status_check" CHECK (("finance_status" = ANY (ARRAY['Pending'::"text", 'Approved'::"text", 'Rejected'::"text", 'Returned'::"text"]))),
    CONSTRAINT "purchase_requests_qty_check" CHECK (("qty" > 0)),
    CONSTRAINT "purchase_requests_status_check" CHECK (("status" = ANY (ARRAY['Pending'::"text", 'Approved'::"text", 'Rejected'::"text", 'Ordered'::"text"])))
);


ALTER TABLE "public"."purchase_requests" OWNER TO "postgres";


ALTER TABLE "public"."purchase_requests" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."purchase_requests_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."purchasing_req_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."purchasing_req_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."purchasing_requests" (
    "id" "text" NOT NULL,
    "requested_by" "text" DEFAULT 'Unknown'::"text" NOT NULL,
    "design_id" "text",
    "sku" "text" DEFAULT ''::"text" NOT NULL,
    "product_name" "text" NOT NULL,
    "unit" "text" DEFAULT 'pcs'::"text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "status" "text" DEFAULT 'Requested'::"text" NOT NULL,
    "in_inventory" boolean DEFAULT false NOT NULL,
    "note" "text" DEFAULT ''::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "purchasing_requests_qty_check" CHECK (("qty" > (0)::numeric)),
    CONSTRAINT "purchasing_requests_status_check" CHECK (("status" = ANY (ARRAY['Requested'::"text", 'Purchased'::"text"])))
);


ALTER TABLE "public"."purchasing_requests" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."rcp_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."rcp_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."receipts" (
    "id" bigint NOT NULL,
    "code" "text",
    "type" "text" NOT NULL,
    "purchase_order_id" bigint,
    "delivery_id" bigint,
    "issued_by" "uuid",
    "issued_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "receipts_check" CHECK ((("purchase_order_id" IS NOT NULL) OR ("delivery_id" IS NOT NULL))),
    CONSTRAINT "receipts_type_check" CHECK (("type" = ANY (ARRAY['purchase_order'::"text", 'delivery'::"text"])))
);


ALTER TABLE "public"."receipts" OWNER TO "postgres";


ALTER TABLE "public"."receipts" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."receipts_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."requisition_approvals" (
    "id" bigint NOT NULL,
    "workflow_id" bigint NOT NULL,
    "decision" "text" NOT NULL,
    "remarks" "text" DEFAULT ''::"text" NOT NULL,
    "decided_by" "uuid" DEFAULT "auth"."uid"(),
    "decided_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "requisition_approvals_decision_check" CHECK (("decision" = ANY (ARRAY['Approved'::"text", 'Rejected'::"text"])))
);


ALTER TABLE "public"."requisition_approvals" OWNER TO "postgres";


ALTER TABLE "public"."requisition_approvals" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."requisition_approvals_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."requisition_releases" (
    "id" bigint NOT NULL,
    "workflow_id" bigint NOT NULL,
    "requisition_id" "text" NOT NULL,
    "item_id" bigint NOT NULL,
    "sku" "text" NOT NULL,
    "qty" numeric(14,3) NOT NULL,
    "movement_id" bigint NOT NULL,
    "request_key" "text" NOT NULL,
    "released_by" "uuid" DEFAULT "auth"."uid"(),
    "released_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "source_table" "text" DEFAULT 'marketing'::"text" NOT NULL,
    CONSTRAINT "requisition_releases_qty_check" CHECK (("qty" > (0)::numeric))
);


ALTER TABLE "public"."requisition_releases" OWNER TO "postgres";


ALTER TABLE "public"."requisition_releases" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."requisition_releases_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."requisition_status_history" (
    "id" bigint NOT NULL,
    "workflow_id" bigint NOT NULL,
    "from_stage" "text",
    "to_stage" "text" NOT NULL,
    "note" "text" DEFAULT ''::"text" NOT NULL,
    "changed_by" "uuid" DEFAULT "auth"."uid"(),
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."requisition_status_history" OWNER TO "postgres";


ALTER TABLE "public"."requisition_status_history" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."requisition_status_history_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."requisition_workflow" (
    "id" bigint NOT NULL,
    "source_table" "text" NOT NULL,
    "source_id" "text" NOT NULL,
    "reference" "text",
    "department" "text" NOT NULL,
    "workflow_stage" "text" DEFAULT 'Admin Review'::"text" NOT NULL,
    "submitted_by" "uuid",
    "reviewed_by" "uuid",
    "reviewed_at" timestamp with time zone,
    "admin_remarks" "text" DEFAULT ''::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "requisition_workflow_source_table_check" CHECK (("source_table" = ANY (ARRAY['marketing'::"text", 'logistics'::"text"]))),
    CONSTRAINT "requisition_workflow_workflow_stage_check" CHECK (("workflow_stage" = ANY (ARRAY['Admin Review'::"text", 'Rejected'::"text", 'Inventory Validation'::"text", 'Partially Released'::"text", 'Released'::"text", 'Awaiting Procurement'::"text", 'Completed'::"text"])))
);


ALTER TABLE "public"."requisition_workflow" OWNER TO "postgres";


ALTER TABLE "public"."requisition_workflow" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."requisition_workflow_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE SEQUENCE IF NOT EXISTS "public"."sup_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."sup_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."suppliers" (
    "id" bigint NOT NULL,
    "code" "text",
    "name" "text" NOT NULL,
    "supplies" "text",
    "contact" "text",
    "status" "text" DEFAULT 'Active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "suppliers_status_check" CHECK (("status" = ANY (ARRAY['Active'::"text", 'Inactive'::"text"])))
);


ALTER TABLE "public"."suppliers" OWNER TO "postgres";


ALTER TABLE "public"."suppliers" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."suppliers_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE OR REPLACE VIEW "public"."v_admin_requisitions" AS
 SELECT "w"."id" AS "workflow_id",
    "w"."source_table",
    "w"."source_id",
    "w"."reference",
    "w"."department",
    "w"."workflow_stage",
    "w"."submitted_by",
    "p"."username" AS "submitted_by_name",
    "w"."reviewed_by",
    "w"."reviewed_at",
    "w"."admin_remarks",
    "m"."project" AS "title",
    "m"."reason",
    "m"."needed_by",
    "m"."status" AS "source_status",
    "m"."created_at" AS "submitted_at",
    ( SELECT COALESCE("jsonb_agg"("jsonb_build_object"('id', "i"."id", 'sku', "i"."sku", 'name', "i"."material_name", 'unit', "i"."unit", 'qty', "i"."qty", 'released', "i"."released") ORDER BY "i"."id"), '[]'::"jsonb") AS "coalesce"
           FROM "public"."marketing_requisition_items" "i"
          WHERE ("i"."requisition_id" = "m"."id")) AS "items",
    "m"."inventory_confirmed"
   FROM (("public"."requisition_workflow" "w"
     JOIN "public"."marketing_requisitions" "m" ON ((("w"."source_table" = 'marketing'::"text") AND ("m"."id" = "w"."source_id"))))
     LEFT JOIN "public"."profiles" "p" ON (("p"."id" = "w"."submitted_by")))
  WHERE "public"."rw_can_view"("w"."department", "w"."submitted_by")
UNION ALL
 SELECT "w"."id" AS "workflow_id",
    "w"."source_table",
    "w"."source_id",
    "w"."reference",
    "w"."department",
    "w"."workflow_stage",
    "w"."submitted_by",
    "p"."username" AS "submitted_by_name",
    "w"."reviewed_by",
    "w"."reviewed_at",
    "w"."admin_remarks",
    COALESCE(NULLIF("l"."purpose", ''::"text"), "l"."item") AS "title",
    "l"."reason",
    "l"."needed_by",
    "l"."status" AS "source_status",
    "l"."created_at" AS "submitted_at",
    COALESCE(( SELECT "jsonb_agg"("jsonb_build_object"('id', "i"."id", 'sku', "i"."sku", 'name', "i"."item", 'unit', "i"."unit", 'qty', "i"."qty", 'released', "i"."released") ORDER BY "i"."id") AS "jsonb_agg"
           FROM "public"."logistics_requisition_items" "i"
          WHERE ("i"."requisition_id" = "l"."id")), "jsonb_build_array"("jsonb_build_object"('id', NULL::"unknown", 'sku', NULL::"unknown", 'name', "l"."item", 'unit', 'pcs', 'qty', "l"."qty", 'released', NULL::"unknown"))) AS "items",
    false AS "inventory_confirmed"
   FROM (("public"."requisition_workflow" "w"
     JOIN "public"."logistics_requisitions" "l" ON ((("w"."source_table" = 'logistics'::"text") AND (("l"."id")::"text" = "w"."source_id"))))
     LEFT JOIN "public"."profiles" "p" ON (("p"."id" = "w"."submitted_by")))
  WHERE "public"."rw_can_view"("w"."department", "w"."submitted_by");


ALTER VIEW "public"."v_admin_requisitions" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_purchase_costs" AS
 SELECT "po"."id" AS "po_id",
    "po"."code" AS "po_code",
    "po"."order_date",
    "po"."status" AS "po_status",
    "s"."name" AS "supplier",
    "po"."item",
    "po"."qty",
    "po"."total",
    "pr"."id" AS "pr_id",
    "pr"."code" AS "pr_code",
    "pr"."est_cost",
    COALESCE("w"."department", 'Procurement'::"text") AS "department",
    COALESCE("pr"."requisition_id", ("pr"."logistics_requisition_id")::"text") AS "requisition_ref",
    ( SELECT COALESCE("sum"("d"."accepted_qty"), (0)::bigint) AS "coalesce"
           FROM "public"."deliveries" "d"
          WHERE ("d"."purchase_order_id" = "po"."id")) AS "accepted_qty",
    ( SELECT COALESCE("sum"("e"."amount"), (0)::numeric) AS "coalesce"
           FROM "public"."expenses" "e"
          WHERE ("e"."purchase_order_id" = "po"."id")) AS "recorded_expenses"
   FROM ((("public"."purchase_orders" "po"
     LEFT JOIN "public"."suppliers" "s" ON (("s"."id" = "po"."supplier_id")))
     LEFT JOIN "public"."purchase_requests" "pr" ON (("pr"."id" = "po"."purchase_request_id")))
     LEFT JOIN "public"."requisition_workflow" "w" ON (((("w"."source_table" = 'marketing'::"text") AND ("w"."source_id" = "pr"."requisition_id")) OR (("w"."source_table" = 'logistics'::"text") AND ("w"."source_id" = ("pr"."logistics_requisition_id")::"text")))))
  WHERE ("public"."rw_is_finance"() OR "public"."rw_is_admin"());


ALTER VIEW "public"."v_purchase_costs" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_department_budgets" AS
 SELECT "id",
    "department",
    "period_start",
    "period_end",
    "amount",
    "notes",
    COALESCE(( SELECT "sum"("e"."amount") AS "sum"
           FROM "public"."expenses" "e"
          WHERE (("e"."department" = "b"."department") AND (("e"."expense_date" >= "b"."period_start") AND ("e"."expense_date" <= "b"."period_end")))), (0)::numeric) AS "expenses_total",
    COALESCE(( SELECT "sum"("pc"."total") AS "sum"
           FROM "public"."v_purchase_costs" "pc"
          WHERE (("pc"."department" = "b"."department") AND (("pc"."order_date" >= "b"."period_start") AND ("pc"."order_date" <= "b"."period_end")) AND ("pc"."po_status" <> 'Cancelled'::"text") AND ("pc"."recorded_expenses" = (0)::numeric))), (0)::numeric) AS "po_committed"
   FROM "public"."department_budgets" "b"
  WHERE ("public"."rw_is_finance"() OR "public"."rw_is_admin"());


ALTER VIEW "public"."v_department_budgets" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_finance_purchase_requests" AS
 SELECT "pr"."id",
    "pr"."code",
    "pr"."item",
    "pr"."product_sku",
    "pr"."qty",
    "pr"."est_cost",
    "pr"."status",
    "pr"."finance_status",
    "pr"."finance_remarks",
    "pr"."finance_at",
    "pr"."created_at",
    COALESCE("pr"."requisition_id", ("pr"."logistics_requisition_id")::"text") AS "requisition_ref",
        CASE
            WHEN ("pr"."requisition_id" IS NOT NULL) THEN 'marketing'::"text"
            WHEN ("pr"."logistics_requisition_id" IS NOT NULL) THEN 'logistics'::"text"
            WHEN ("pr"."inventory_request_id" IS NOT NULL) THEN 'inventory'::"text"
            ELSE 'procurement'::"text"
        END AS "origin",
    "initcap"(COALESCE("w"."department",
        CASE
            WHEN ("ipr"."origin_department" ~~* 'marketing%'::"text") THEN 'Marketing'::"text"
            ELSE "ipr"."origin_department"
        END, 'Procurement'::"text")) AS "department",
    "s"."name" AS "supplier"
   FROM ((("public"."purchase_requests" "pr"
     LEFT JOIN "public"."suppliers" "s" ON (("s"."id" = "pr"."supplier_id")))
     LEFT JOIN "public"."inventory_purchase_requests" "ipr" ON (("ipr"."id" = "pr"."inventory_request_id")))
     LEFT JOIN "public"."requisition_workflow" "w" ON (((("w"."source_table" = 'marketing'::"text") AND ("w"."source_id" = "pr"."requisition_id")) OR (("w"."source_table" = 'logistics'::"text") AND ("w"."source_id" = ("pr"."logistics_requisition_id")::"text")))))
  WHERE ("public"."rw_is_finance"() OR "public"."rw_is_admin"());


ALTER VIEW "public"."v_finance_purchase_requests" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_requisition_procurement" AS
 SELECT COALESCE("pr"."requisition_id", ("pr"."logistics_requisition_id")::"text") AS "requisition_id",
    "pr"."id" AS "pr_id",
    "pr"."code" AS "pr_code",
    "pr"."item",
    "pr"."qty" AS "pr_qty",
    "pr"."est_cost",
    "pr"."status" AS "pr_status",
    "po"."id" AS "po_id",
    "po"."code" AS "po_code",
    "po"."status" AS "po_status",
    "po"."total" AS "po_total",
    "d"."id" AS "delivery_id",
    "d"."code" AS "delivery_code",
    "d"."status" AS "delivery_status",
    "d"."received_date",
    "d"."accepted_qty",
        CASE
            WHEN ("pr"."requisition_id" IS NOT NULL) THEN 'marketing'::"text"
            ELSE 'logistics'::"text"
        END AS "source_table"
   FROM (("public"."purchase_requests" "pr"
     LEFT JOIN "public"."purchase_orders" "po" ON (("po"."purchase_request_id" = "pr"."id")))
     LEFT JOIN "public"."deliveries" "d" ON (("d"."purchase_order_id" = "po"."id")))
  WHERE ((("pr"."requisition_id" IS NOT NULL) OR ("pr"."logistics_requisition_id" IS NOT NULL)) AND (EXISTS ( SELECT 1
           FROM "public"."requisition_workflow" "w"
          WHERE (((("w"."source_table" = 'marketing'::"text") AND ("w"."source_id" = "pr"."requisition_id")) OR (("w"."source_table" = 'logistics'::"text") AND ("w"."source_id" = ("pr"."logistics_requisition_id")::"text"))) AND "public"."rw_can_view"("w"."department", "w"."submitted_by")))));


ALTER VIEW "public"."v_requisition_procurement" OWNER TO "postgres";


ALTER TABLE ONLY "public"."deliveries"
    ADD CONSTRAINT "deliveries_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."deliveries"
    ADD CONSTRAINT "deliveries_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."delivery_discrepancies"
    ADD CONSTRAINT "delivery_discrepancies_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."delivery_discrepancies"
    ADD CONSTRAINT "delivery_discrepancies_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."department_budgets"
    ADD CONSTRAINT "department_budgets_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."expenses"
    ADD CONSTRAINT "expenses_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."expenses"
    ADD CONSTRAINT "expenses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."inventory_movements"
    ADD CONSTRAINT "inventory_movements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."inventory_movements"
    ADD CONSTRAINT "inventory_movements_ref_no_key" UNIQUE ("ref_no");



ALTER TABLE ONLY "public"."inventory_products"
    ADD CONSTRAINT "inventory_products_pkey" PRIMARY KEY ("sku");



ALTER TABLE ONLY "public"."inventory_purchase_requests"
    ADD CONSTRAINT "inventory_purchase_requests_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."inventory_purchase_requests"
    ADD CONSTRAINT "inventory_purchase_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."inventory_release_keys"
    ADD CONSTRAINT "inventory_release_keys_pkey" PRIMARY KEY ("request_key");



ALTER TABLE ONLY "public"."inventory_requisition_checks"
    ADD CONSTRAINT "inventory_requisition_checks_pkey" PRIMARY KEY ("requisition_id");



ALTER TABLE ONLY "public"."logistics_requisition_items"
    ADD CONSTRAINT "logistics_requisition_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."logistics_requisitions"
    ADD CONSTRAINT "logistics_requisitions_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."logistics_requisitions"
    ADD CONSTRAINT "logistics_requisitions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_design_files"
    ADD CONSTRAINT "marketing_design_files_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_design_materials"
    ADD CONSTRAINT "marketing_design_materials_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_designs"
    ADD CONSTRAINT "marketing_designs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_notifications"
    ADD CONSTRAINT "marketing_notifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_requisition_events"
    ADD CONSTRAINT "marketing_requisition_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_requisition_items"
    ADD CONSTRAINT "marketing_requisition_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_requisitions"
    ADD CONSTRAINT "marketing_requisitions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."marketing_settings"
    ADD CONSTRAINT "marketing_settings_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."marketing_stock_alerts"
    ADD CONSTRAINT "marketing_stock_alerts_pkey" PRIMARY KEY ("sku");



ALTER TABLE ONLY "public"."procurement_preparation_history"
    ADD CONSTRAINT "procurement_preparation_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_username_key" UNIQUE ("username");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."purchasing_requests"
    ADD CONSTRAINT "purchasing_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."requisition_approvals"
    ADD CONSTRAINT "requisition_approvals_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."requisition_releases"
    ADD CONSTRAINT "requisition_releases_movement_id_key" UNIQUE ("movement_id");



ALTER TABLE ONLY "public"."requisition_releases"
    ADD CONSTRAINT "requisition_releases_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."requisition_status_history"
    ADD CONSTRAINT "requisition_status_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."requisition_workflow"
    ADD CONSTRAINT "requisition_workflow_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."suppliers"
    ADD CONSTRAINT "suppliers_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."suppliers"
    ADD CONSTRAINT "suppliers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."department_budgets"
    ADD CONSTRAINT "uq_budget_dept_period" UNIQUE ("department", "period_start", "period_end");



ALTER TABLE ONLY "public"."requisition_releases"
    ADD CONSTRAINT "uq_release_key_item" UNIQUE ("request_key", "item_id");



ALTER TABLE ONLY "public"."requisition_workflow"
    ADD CONSTRAINT "uq_requisition_workflow_source" UNIQUE ("source_table", "source_id");



CREATE INDEX "idx_expenses_date" ON "public"."expenses" USING "btree" ("expense_date");



CREATE INDEX "idx_expenses_po" ON "public"."expenses" USING "btree" ("purchase_order_id");



CREATE INDEX "idx_inv_checks_req" ON "public"."inventory_requisition_checks" USING "btree" ("requisition_id");



CREATE INDEX "idx_inv_movements_date" ON "public"."inventory_movements" USING "btree" ("movement_date");



CREATE INDEX "idx_inv_movements_sku" ON "public"."inventory_movements" USING "btree" ("sku");



CREATE INDEX "idx_inv_pr_design" ON "public"."inventory_purchase_requests" USING "btree" ("design_id");



CREATE INDEX "idx_inv_pr_po" ON "public"."inventory_purchase_requests" USING "btree" ("po_code");



CREATE INDEX "idx_inv_pr_sku" ON "public"."inventory_purchase_requests" USING "btree" ("sku");



CREATE INDEX "idx_inv_pr_status" ON "public"."inventory_purchase_requests" USING "btree" ("status");



CREATE INDEX "idx_lrq_items_req" ON "public"."logistics_requisition_items" USING "btree" ("requisition_id");



CREATE INDEX "idx_mkt_dfiles_design" ON "public"."marketing_design_files" USING "btree" ("design_id");



CREATE INDEX "idx_mkt_dmat_design" ON "public"."marketing_design_materials" USING "btree" ("design_id");



CREATE INDEX "idx_mkt_events_req" ON "public"."marketing_requisition_events" USING "btree" ("requisition_id");



CREATE INDEX "idx_mkt_items_req" ON "public"."marketing_requisition_items" USING "btree" ("requisition_id");



CREATE INDEX "idx_mkt_notif_created" ON "public"."marketing_notifications" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_pr_logistics_req" ON "public"."purchase_requests" USING "btree" ("logistics_requisition_id");



CREATE INDEX "idx_purch_created" ON "public"."purchasing_requests" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_purch_design" ON "public"."purchasing_requests" USING "btree" ("design_id");



CREATE INDEX "idx_rapp_wf" ON "public"."requisition_approvals" USING "btree" ("workflow_id");



CREATE INDEX "idx_rhist_wf" ON "public"."requisition_status_history" USING "btree" ("workflow_id");



CREATE INDEX "idx_rrel_req" ON "public"."requisition_releases" USING "btree" ("requisition_id");



CREATE INDEX "idx_rw_dept" ON "public"."requisition_workflow" USING "btree" ("department");



CREATE INDEX "idx_rw_stage" ON "public"."requisition_workflow" USING "btree" ("workflow_stage");



CREATE UNIQUE INDEX "uq_inv_movements_delivery_ref" ON "public"."inventory_movements" USING "btree" ("reference") WHERE ("reference" ~~ 'Delivery stock-in: %'::"text");



CREATE UNIQUE INDEX "uq_marketing_design_name" ON "public"."marketing_designs" USING "btree" ("lower"("name"));



CREATE OR REPLACE TRIGGER "trg_aa_rw_guard_po" BEFORE INSERT ON "public"."purchase_orders" FOR EACH ROW EXECUTE FUNCTION "public"."rw_guard_po"();



CREATE OR REPLACE TRIGGER "trg_del_code" BEFORE INSERT ON "public"."deliveries" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('DEL', 'public.del_seq', 'year');



CREATE OR REPLACE TRIGGER "trg_dsc_code" BEFORE INSERT ON "public"."delivery_discrepancies" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('DSC', 'public.dsc_seq');



CREATE OR REPLACE TRIGGER "trg_exp_code" BEFORE INSERT ON "public"."expenses" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('EXP', 'public.exp_seq', 'year');



CREATE OR REPLACE TRIGGER "trg_inv_link_po" AFTER INSERT ON "public"."purchase_orders" FOR EACH ROW EXECUTE FUNCTION "public"."inv_link_purchase_order"();



CREATE OR REPLACE TRIGGER "trg_inv_pr_after_update" AFTER UPDATE OF "status" ON "public"."inventory_purchase_requests" FOR EACH ROW EXECUTE FUNCTION "public"."inv_pr_after_update"();



CREATE OR REPLACE TRIGGER "trg_inv_pr_finance_rejected" AFTER UPDATE OF "status" ON "public"."purchase_requests" FOR EACH ROW WHEN ((("new"."status" = 'Rejected'::"text") AND ("old"."status" IS DISTINCT FROM 'Rejected'::"text"))) EXECUTE FUNCTION "public"."inv_pr_finance_rejected"();



CREATE OR REPLACE TRIGGER "trg_inv_pr_touch" BEFORE UPDATE ON "public"."inventory_purchase_requests" FOR EACH ROW EXECUTE FUNCTION "public"."inventory_touch"();



CREATE OR REPLACE TRIGGER "trg_inv_sync_delivery" AFTER INSERT OR UPDATE ON "public"."deliveries" FOR EACH ROW EXECUTE FUNCTION "public"."inv_sync_delivery"();



CREATE OR REPLACE TRIGGER "trg_inventory_apply_movement" BEFORE INSERT ON "public"."inventory_movements" FOR EACH ROW EXECUTE FUNCTION "public"."inventory_apply_movement"();



CREATE OR REPLACE TRIGGER "trg_inventory_product_sku" BEFORE INSERT ON "public"."inventory_products" FOR EACH ROW EXECUTE FUNCTION "public"."inventory_product_before_insert"();



CREATE OR REPLACE TRIGGER "trg_lrq_code" BEFORE INSERT ON "public"."logistics_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('LRQ', 'public.lrq_seq');



CREATE OR REPLACE TRIGGER "trg_mkt_design_id" BEFORE INSERT ON "public"."marketing_designs" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_design_before_insert"();



CREATE OR REPLACE TRIGGER "trg_mkt_design_touch" BEFORE UPDATE ON "public"."marketing_designs" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_touch"();



CREATE OR REPLACE TRIGGER "trg_mkt_low_stock" AFTER UPDATE OF "qty", "min_level" ON "public"."inventory_products" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_low_stock_trigger"();



CREATE OR REPLACE TRIGGER "trg_mkt_req_changed" AFTER UPDATE ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_req_after_update"();



CREATE OR REPLACE TRIGGER "trg_mkt_req_created" AFTER INSERT ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_req_after_insert"();



CREATE OR REPLACE TRIGGER "trg_mkt_req_id" BEFORE INSERT ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_req_before_insert"();



CREATE OR REPLACE TRIGGER "trg_mkt_req_touch" BEFORE UPDATE ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_touch"();



CREATE OR REPLACE TRIGGER "trg_po_code" BEFORE INSERT ON "public"."purchase_orders" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('PO', 'public.po_seq', 'year');



CREATE OR REPLACE TRIGGER "trg_pr_code" BEFORE INSERT ON "public"."purchase_requests" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('PR', 'public.pr_seq');



CREATE OR REPLACE TRIGGER "trg_procurement_submission_guard" BEFORE UPDATE ON "public"."purchase_requests" FOR EACH ROW EXECUTE FUNCTION "public"."procurement_submission_guard"();



CREATE OR REPLACE TRIGGER "trg_purch_changed" AFTER UPDATE ON "public"."purchasing_requests" FOR EACH ROW EXECUTE FUNCTION "public"."purchasing_after_update"();



CREATE OR REPLACE TRIGGER "trg_purch_created" AFTER INSERT ON "public"."purchasing_requests" FOR EACH ROW EXECUTE FUNCTION "public"."purchasing_after_insert"();



CREATE OR REPLACE TRIGGER "trg_purch_id" BEFORE INSERT ON "public"."purchasing_requests" FOR EACH ROW EXECUTE FUNCTION "public"."purchasing_before_insert"();



CREATE OR REPLACE TRIGGER "trg_purch_touch" BEFORE UPDATE ON "public"."purchasing_requests" FOR EACH ROW EXECUTE FUNCTION "public"."marketing_touch"();



CREATE OR REPLACE TRIGGER "trg_rcp_code" BEFORE INSERT ON "public"."receipts" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('RCP', 'public.rcp_seq', 'year');



CREATE OR REPLACE TRIGGER "trg_rw_log_stage" AFTER INSERT OR UPDATE ON "public"."requisition_workflow" FOR EACH ROW EXECUTE FUNCTION "public"."rw_log_stage"();



CREATE OR REPLACE TRIGGER "trg_rw_touch" BEFORE UPDATE ON "public"."requisition_workflow" FOR EACH ROW EXECUTE FUNCTION "public"."rw_touch"();



CREATE OR REPLACE TRIGGER "trg_sup_code" BEFORE INSERT ON "public"."suppliers" FOR EACH ROW EXECUTE FUNCTION "public"."set_code"('SUP', 'public.sup_seq');



CREATE OR REPLACE TRIGGER "trg_zz_rw_force_pending" BEFORE INSERT ON "public"."logistics_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_force_pending"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_force_pending_mkt" BEFORE INSERT ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_force_pending"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_guard_delivery" BEFORE UPDATE ON "public"."deliveries" FOR EACH ROW EXECUTE FUNCTION "public"."rw_guard_delivery"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_guard_logistics" BEFORE UPDATE OF "status" ON "public"."logistics_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_guard_decision"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_guard_marketing" BEFORE UPDATE OF "status" ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_guard_decision"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_guard_pr" BEFORE INSERT OR UPDATE ON "public"."purchase_requests" FOR EACH ROW EXECUTE FUNCTION "public"."rw_guard_pr"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_logistics_ai" AFTER INSERT ON "public"."logistics_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_logistics_after_insert"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_logistics_status_au" AFTER UPDATE OF "status" ON "public"."logistics_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_sync_status"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_marketing_ai" AFTER INSERT ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_marketing_after_insert"();



CREATE OR REPLACE TRIGGER "trg_zz_rw_marketing_status_au" AFTER UPDATE OF "status" ON "public"."marketing_requisitions" FOR EACH ROW EXECUTE FUNCTION "public"."rw_sync_status"();



ALTER TABLE ONLY "public"."deliveries"
    ADD CONSTRAINT "deliveries_purchase_order_id_fkey" FOREIGN KEY ("purchase_order_id") REFERENCES "public"."purchase_orders"("id");



ALTER TABLE ONLY "public"."deliveries"
    ADD CONSTRAINT "deliveries_received_by_fkey" FOREIGN KEY ("received_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."deliveries"
    ADD CONSTRAINT "deliveries_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id");



ALTER TABLE ONLY "public"."delivery_discrepancies"
    ADD CONSTRAINT "delivery_discrepancies_delivery_id_fkey" FOREIGN KEY ("delivery_id") REFERENCES "public"."deliveries"("id");



ALTER TABLE ONLY "public"."delivery_discrepancies"
    ADD CONSTRAINT "delivery_discrepancies_reported_by_fkey" FOREIGN KEY ("reported_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."delivery_discrepancies"
    ADD CONSTRAINT "delivery_discrepancies_resolved_by_fkey" FOREIGN KEY ("resolved_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."department_budgets"
    ADD CONSTRAINT "department_budgets_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."expenses"
    ADD CONSTRAINT "expenses_purchase_order_id_fkey" FOREIGN KEY ("purchase_order_id") REFERENCES "public"."purchase_orders"("id");



ALTER TABLE ONLY "public"."expenses"
    ADD CONSTRAINT "expenses_recorded_by_fkey" FOREIGN KEY ("recorded_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."inventory_movements"
    ADD CONSTRAINT "inventory_movements_sku_fkey" FOREIGN KEY ("sku") REFERENCES "public"."inventory_products"("sku") ON UPDATE CASCADE ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."inventory_purchase_requests"
    ADD CONSTRAINT "inventory_purchase_requests_sku_fkey" FOREIGN KEY ("sku") REFERENCES "public"."inventory_products"("sku") ON UPDATE CASCADE ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."logistics_requisition_items"
    ADD CONSTRAINT "logistics_requisition_items_requisition_id_fkey" FOREIGN KEY ("requisition_id") REFERENCES "public"."logistics_requisitions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."logistics_requisitions"
    ADD CONSTRAINT "logistics_requisitions_approved_by_fkey" FOREIGN KEY ("approved_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."logistics_requisitions"
    ADD CONSTRAINT "logistics_requisitions_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."logistics_requisition_items"
    ADD CONSTRAINT "lrq_items_sku_fkey" FOREIGN KEY ("sku") REFERENCES "public"."inventory_products"("sku") ON UPDATE CASCADE ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."marketing_design_files"
    ADD CONSTRAINT "marketing_design_files_design_id_fkey" FOREIGN KEY ("design_id") REFERENCES "public"."marketing_designs"("id") ON UPDATE CASCADE ON DELETE CASCADE;



ALTER TABLE ONLY "public"."marketing_design_materials"
    ADD CONSTRAINT "marketing_design_materials_design_id_fkey" FOREIGN KEY ("design_id") REFERENCES "public"."marketing_designs"("id") ON UPDATE CASCADE ON DELETE CASCADE;



ALTER TABLE ONLY "public"."marketing_requisition_events"
    ADD CONSTRAINT "marketing_requisition_events_requisition_id_fkey" FOREIGN KEY ("requisition_id") REFERENCES "public"."marketing_requisitions"("id") ON UPDATE CASCADE ON DELETE CASCADE;



ALTER TABLE ONLY "public"."marketing_requisition_items"
    ADD CONSTRAINT "marketing_requisition_items_requisition_id_fkey" FOREIGN KEY ("requisition_id") REFERENCES "public"."marketing_requisitions"("id") ON UPDATE CASCADE ON DELETE CASCADE;



ALTER TABLE ONLY "public"."marketing_settings"
    ADD CONSTRAINT "marketing_settings_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "pr_requisition_fk" FOREIGN KEY ("requisition_id") REFERENCES "public"."marketing_requisitions"("id");



ALTER TABLE ONLY "public"."procurement_preparation_history"
    ADD CONSTRAINT "procurement_preparation_history_purchase_request_id_fkey" FOREIGN KEY ("purchase_request_id") REFERENCES "public"."purchase_requests"("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_purchase_request_id_fkey" FOREIGN KEY ("purchase_request_id") REFERENCES "public"."purchase_requests"("id");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_approved_by_fkey" FOREIGN KEY ("approved_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_finance_by_fkey" FOREIGN KEY ("finance_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_logistics_requisition_id_fkey" FOREIGN KEY ("logistics_requisition_id") REFERENCES "public"."logistics_requisitions"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_requisition_id_fkey" FOREIGN KEY ("requisition_id") REFERENCES "public"."marketing_requisitions"("id");



ALTER TABLE ONLY "public"."purchase_requests"
    ADD CONSTRAINT "purchase_requests_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id");



ALTER TABLE ONLY "public"."purchasing_requests"
    ADD CONSTRAINT "purchasing_requests_design_id_fkey" FOREIGN KEY ("design_id") REFERENCES "public"."marketing_designs"("id") ON UPDATE CASCADE ON DELETE SET NULL;



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_delivery_id_fkey" FOREIGN KEY ("delivery_id") REFERENCES "public"."deliveries"("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_issued_by_fkey" FOREIGN KEY ("issued_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_purchase_order_id_fkey" FOREIGN KEY ("purchase_order_id") REFERENCES "public"."purchase_orders"("id");



ALTER TABLE ONLY "public"."requisition_approvals"
    ADD CONSTRAINT "requisition_approvals_decided_by_fkey" FOREIGN KEY ("decided_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."requisition_approvals"
    ADD CONSTRAINT "requisition_approvals_workflow_id_fkey" FOREIGN KEY ("workflow_id") REFERENCES "public"."requisition_workflow"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."requisition_releases"
    ADD CONSTRAINT "requisition_releases_released_by_fkey" FOREIGN KEY ("released_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."requisition_releases"
    ADD CONSTRAINT "requisition_releases_workflow_id_fkey" FOREIGN KEY ("workflow_id") REFERENCES "public"."requisition_workflow"("id");



ALTER TABLE ONLY "public"."requisition_status_history"
    ADD CONSTRAINT "requisition_status_history_workflow_id_fkey" FOREIGN KEY ("workflow_id") REFERENCES "public"."requisition_workflow"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."requisition_workflow"
    ADD CONSTRAINT "requisition_workflow_reviewed_by_fkey" FOREIGN KEY ("reviewed_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."requisition_workflow"
    ADD CONSTRAINT "requisition_workflow_submitted_by_fkey" FOREIGN KEY ("submitted_by") REFERENCES "public"."profiles"("id");



CREATE POLICY "Admin can view all profiles" ON "public"."profiles" FOR SELECT TO "authenticated" USING (("public"."current_department"() = 'admin'::"text"));



CREATE POLICY "Users can update their own profile" ON "public"."profiles" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "id")) WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "Users can view their own profile" ON "public"."profiles" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "id"));



CREATE POLICY "admin approve" ON "public"."logistics_requisitions" FOR UPDATE TO "authenticated" USING (("lower"("public"."my_department"()) = 'admin'::"text")) WITH CHECK (("lower"("public"."my_department"()) = 'admin'::"text"));



CREATE POLICY "admin_read_design_files" ON "public"."marketing_design_files" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."profiles" "p"
  WHERE (("p"."id" = "auth"."uid"()) AND ("lower"(("p"."department")::"text") = 'admin'::"text")))));



CREATE POLICY "admin_read_design_materials" ON "public"."marketing_design_materials" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."profiles" "p"
  WHERE (("p"."id" = "auth"."uid"()) AND ("lower"(("p"."department")::"text") = 'admin'::"text")))));



CREATE POLICY "admin_read_designs" ON "public"."marketing_designs" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."profiles" "p"
  WHERE (("p"."id" = "auth"."uid"()) AND ("lower"(("p"."department")::"text") = 'admin'::"text")))));



ALTER TABLE "public"."deliveries" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."delivery_discrepancies" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."department_budgets" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."expenses" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "fin_budget_read" ON "public"."department_budgets" FOR SELECT TO "authenticated" USING (("public"."rw_is_finance"() OR "public"."rw_is_admin"()));



CREATE POLICY "fin_budget_write" ON "public"."department_budgets" TO "authenticated" USING ("public"."rw_is_finance"()) WITH CHECK ("public"."rw_is_finance"());



CREATE POLICY "fin_exp_read" ON "public"."expenses" FOR SELECT TO "authenticated" USING (("public"."rw_is_finance"() OR "public"."rw_is_admin"()));



CREATE POLICY "fin_exp_write" ON "public"."expenses" TO "authenticated" USING ("public"."rw_is_finance"()) WITH CHECK ("public"."rw_is_finance"());



CREATE POLICY "inv_checks_read" ON "public"."inventory_requisition_checks" FOR SELECT TO "authenticated" USING ("public"."is_inventory_staff"());



CREATE POLICY "inv_movements_insert" ON "public"."inventory_movements" FOR INSERT TO "authenticated" WITH CHECK ("public"."is_inventory_staff"());



CREATE POLICY "inv_movements_read" ON "public"."inventory_movements" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "inv_pr_read" ON "public"."inventory_purchase_requests" FOR SELECT TO "authenticated" USING ("public"."inv_can_view_purchasing"());



CREATE POLICY "inv_products_insert" ON "public"."inventory_products" FOR INSERT TO "authenticated" WITH CHECK ("public"."is_inventory_staff"());



CREATE POLICY "inv_products_read" ON "public"."inventory_products" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "inv_products_update" ON "public"."inventory_products" FOR UPDATE TO "authenticated" USING ("public"."is_inventory_staff"()) WITH CHECK ("public"."is_inventory_staff"());



CREATE POLICY "inv_purchases_read" ON "public"."inventory_purchase_requests" FOR SELECT TO "authenticated" USING (("public"."is_inventory_staff"() OR "public"."is_purchasing_staff"()));



CREATE POLICY "inv_read_deliveries" ON "public"."deliveries" FOR SELECT TO "authenticated" USING ("public"."is_inventory_staff"());



CREATE POLICY "inv_read_marketing_requisition_items" ON "public"."marketing_requisition_items" FOR SELECT TO "authenticated" USING (("public"."is_inventory_staff"() AND (EXISTS ( SELECT 1
   FROM "public"."marketing_requisitions" "q"
  WHERE (("q"."id" = "marketing_requisition_items"."requisition_id") AND ("q"."status" = ANY (ARRAY['Approved'::"text", 'Partial'::"text", 'Completed'::"text"])))))));



CREATE POLICY "inv_read_marketing_requisitions" ON "public"."marketing_requisitions" FOR SELECT TO "authenticated" USING (("public"."is_inventory_staff"() AND ("status" = ANY (ARRAY['Approved'::"text", 'Partial'::"text", 'Completed'::"text"]))));



CREATE POLICY "inv_read_purchase_orders" ON "public"."purchase_orders" FOR SELECT TO "authenticated" USING ("public"."is_inventory_staff"());



CREATE POLICY "inv_read_purchase_requests" ON "public"."purchase_requests" FOR SELECT TO "authenticated" USING ("public"."is_inventory_staff"());



CREATE POLICY "inv_read_suppliers" ON "public"."suppliers" FOR SELECT TO "authenticated" USING ("public"."is_inventory_staff"());



ALTER TABLE "public"."inventory_movements" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."inventory_products" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."inventory_purchase_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."inventory_release_keys" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."inventory_requisition_checks" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "logistics insert" ON "public"."logistics_requisitions" FOR INSERT TO "authenticated" WITH CHECK (("lower"("public"."my_department"()) = ANY (ARRAY['logistics'::"text", 'admin'::"text"])));



CREATE POLICY "logistics items insert" ON "public"."logistics_requisition_items" FOR INSERT TO "authenticated" WITH CHECK (("lower"("public"."my_department"()) = ANY (ARRAY['logistics'::"text", 'admin'::"text"])));



ALTER TABLE "public"."logistics_requisition_items" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."logistics_requisitions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "lrq_items_read" ON "public"."logistics_requisition_items" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."marketing_design_files" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_design_materials" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_designs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_notifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_requisition_events" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_requisition_items" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_requisitions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."marketing_stock_alerts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "mkt_designs_delete" ON "public"."marketing_designs" FOR DELETE TO "authenticated" USING ("public"."is_marketing_staff"());



CREATE POLICY "mkt_designs_read" ON "public"."marketing_designs" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_designs_update" ON "public"."marketing_designs" FOR UPDATE TO "authenticated" USING (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text", 'procurement'::"text"]))) WITH CHECK (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text", 'procurement'::"text"])));



CREATE POLICY "mkt_dfiles_read" ON "public"."marketing_design_files" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_dmat_read" ON "public"."marketing_design_materials" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_events_read" ON "public"."marketing_requisition_events" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_items_read" ON "public"."marketing_requisition_items" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_items_update" ON "public"."marketing_requisition_items" FOR UPDATE TO "authenticated" USING (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text"]))) WITH CHECK (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text"])));



CREATE POLICY "mkt_notif_delete" ON "public"."marketing_notifications" FOR DELETE TO "authenticated" USING ("public"."is_marketing_staff"());



CREATE POLICY "mkt_notif_read" ON "public"."marketing_notifications" FOR SELECT TO "authenticated" USING ("public"."is_marketing_staff"());



CREATE POLICY "mkt_notif_update" ON "public"."marketing_notifications" FOR UPDATE TO "authenticated" USING ("public"."is_marketing_staff"()) WITH CHECK ("public"."is_marketing_staff"());



CREATE POLICY "mkt_req_read" ON "public"."marketing_requisitions" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "mkt_req_update" ON "public"."marketing_requisitions" FOR UPDATE TO "authenticated" USING (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text"]))) WITH CHECK (("public"."current_department"() = ANY (ARRAY['admin'::"text", 'inventory'::"text"])));



CREATE POLICY "mkt_settings_insert" ON "public"."marketing_settings" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "mkt_settings_read" ON "public"."marketing_settings" FOR SELECT TO "authenticated" USING (("user_id" = "auth"."uid"()));



CREATE POLICY "mkt_settings_update" ON "public"."marketing_settings" FOR UPDATE TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "pr_insert" ON "public"."purchasing_requests" FOR INSERT TO "authenticated" WITH CHECK (("public"."current_department"() IS NOT NULL));



CREATE POLICY "pr_read" ON "public"."purchasing_requests" FOR SELECT TO "authenticated" USING ("public"."can_view_marketing"());



CREATE POLICY "pr_update" ON "public"."purchasing_requests" FOR UPDATE TO "authenticated" USING (("public"."current_department"() = ANY (ARRAY['procurement'::"text", 'admin'::"text"]))) WITH CHECK (("public"."current_department"() = ANY (ARRAY['procurement'::"text", 'admin'::"text"])));



CREATE POLICY "procurement logistics read" ON "public"."marketing_requisition_items" FOR SELECT TO "authenticated" USING (("lower"("public"."my_department"()) = ANY (ARRAY['procurement'::"text", 'logistics'::"text"])));



CREATE POLICY "procurement logistics read" ON "public"."marketing_requisitions" FOR SELECT TO "authenticated" USING (("lower"("public"."my_department"()) = ANY (ARRAY['procurement'::"text", 'logistics'::"text"])));



ALTER TABLE "public"."procurement_preparation_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."purchase_orders" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."purchase_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."purchasing_requests" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "rapp_select" ON "public"."requisition_approvals" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."requisition_workflow" "w"
  WHERE ("w"."id" = "requisition_approvals"."workflow_id"))));



CREATE POLICY "read all" ON "public"."deliveries" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."delivery_discrepancies" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."logistics_requisitions" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."purchase_orders" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."purchase_requests" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."receipts" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read all" ON "public"."suppliers" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "read logistics items" ON "public"."logistics_requisition_items" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."receipts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."requisition_approvals" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."requisition_releases" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."requisition_status_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."requisition_workflow" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "rhist_select" ON "public"."requisition_status_history" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."requisition_workflow" "w"
  WHERE ("w"."id" = "requisition_status_history"."workflow_id"))));



CREATE POLICY "rrel_select" ON "public"."requisition_releases" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."requisition_workflow" "w"
  WHERE ("w"."id" = "requisition_releases"."workflow_id"))));



CREATE POLICY "rw_select" ON "public"."requisition_workflow" FOR SELECT TO "authenticated" USING ("public"."rw_can_view"("department", "submitted_by"));



ALTER TABLE "public"."suppliers" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "write by department" ON "public"."deliveries" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"])));



CREATE POLICY "write by department" ON "public"."delivery_discrepancies" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"])));



CREATE POLICY "write by department" ON "public"."purchase_orders" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text", 'Logistics'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text", 'Logistics'::"text"])));



CREATE POLICY "write by department" ON "public"."purchase_requests" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text"])));



CREATE POLICY "write by department" ON "public"."receipts" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Logistics'::"text", 'Procurement'::"text", 'Admin'::"text"])));



CREATE POLICY "write by department" ON "public"."suppliers" TO "authenticated" USING (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text"]))) WITH CHECK (("public"."my_department"() = ANY (ARRAY['Procurement'::"text", 'Admin'::"text"])));





ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";






ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."deliveries";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."inventory_movements";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."inventory_products";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."inventory_purchase_requests";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."inventory_requisition_checks";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."marketing_design_files";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."marketing_designs";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."marketing_notifications";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."marketing_requisitions";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."purchasing_requests";



GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";






















































































































































REVOKE ALL ON FUNCTION "public"."can_view_marketing"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."can_view_marketing"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."can_view_marketing"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."current_department"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."current_department"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."current_department"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_can_view_purchasing"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_can_view_purchasing"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."inv_can_view_purchasing"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_department"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_department"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."inv_department"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_is_admin"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_is_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."inv_is_admin"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_link_purchase_order"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_link_purchase_order"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_pr_after_update"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_pr_after_update"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_pr_finance_rejected"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_pr_finance_rejected"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inv_sync_delivery"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inv_sync_delivery"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_accept_requisition"("p_req" "text", "p_request_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_accept_requisition"("p_req" "text", "p_request_key" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_accept_requisition"("p_req" "text", "p_request_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_apply_movement"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_apply_movement"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_archive_product"("p_sku" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_archive_product"("p_sku" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_archive_product"("p_sku" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_create_purchase_request"("p_source" "text", "p_sku" "text", "p_item_name" "text", "p_unit" "text", "p_qty" numeric, "p_origin_department" "text", "p_requisition_id" "text", "p_inventory_decision" "text", "p_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_create_purchase_request"("p_source" "text", "p_sku" "text", "p_item_name" "text", "p_unit" "text", "p_qty" numeric, "p_origin_department" "text", "p_requisition_id" "text", "p_inventory_decision" "text", "p_notes" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_create_purchase_request"("p_source" "text", "p_sku" "text", "p_item_name" "text", "p_unit" "text", "p_qty" numeric, "p_origin_department" "text", "p_requisition_id" "text", "p_inventory_decision" "text", "p_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_decline_requisition"("p_req" "text", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_decline_requisition"("p_req" "text", "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_decline_requisition"("p_req" "text", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_design_check"("p_design" "text", "p_available" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_design_check"("p_design" "text", "p_available" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_design_check"("p_design" "text", "p_available" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_design_to_purchasing"("p_design" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_design_to_purchasing"("p_design" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_design_to_purchasing"("p_design" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_forward_ipr"("p_id" bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_forward_ipr"("p_id" bigint) TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_next_sku"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_next_sku"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_product_before_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_product_before_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_project_request_shortage"("p_design" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_project_request_shortage"("p_design" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_project_request_shortage"("p_design" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_receive_purchase"("p_id" bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_receive_purchase"("p_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_receive_purchase"("p_id" bigint) TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_record_delivery"("p_delivery" "text", "p_accepted" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_record_delivery"("p_delivery" "text", "p_accepted" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_record_delivery"("p_delivery" "text", "p_accepted" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_stock_in_delivery"("p_delivery" "text", "p_accepted" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_stock_in_delivery"("p_delivery" "text", "p_accepted" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_sync_deliveries"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_sync_deliveries"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_sync_deliveries"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_touch"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_touch"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."inventory_update_product"("p_sku" "text", "p_name" "text", "p_category" "text", "p_location" "text", "p_unit" "text", "p_qty" numeric, "p_min_level" numeric, "p_unit_cost" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."inventory_update_product"("p_sku" "text", "p_name" "text", "p_category" "text", "p_location" "text", "p_unit" "text", "p_qty" numeric, "p_min_level" numeric, "p_unit_cost" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."inventory_update_product"("p_sku" "text", "p_name" "text", "p_category" "text", "p_location" "text", "p_unit" "text", "p_qty" numeric, "p_min_level" numeric, "p_unit_cost" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_admin_user"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_admin_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_admin_user"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_inventory_staff"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_inventory_staff"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_inventory_staff"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_marketing_staff"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_marketing_staff"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_marketing_staff"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_purchasing_staff"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_purchasing_staff"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_purchasing_staff"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."logistics_submit_requisition"("p_purpose" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."logistics_submit_requisition"("p_purpose" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."logistics_submit_requisition"("p_purpose" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_check_low_stock"("p_sku" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_check_low_stock"("p_sku" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_demo_design_step"("p_design" "text", "p_action" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_demo_design_step"("p_design" "text", "p_action" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_demo_step"("p_req" "text", "p_action" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_demo_step"("p_req" "text", "p_action" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_design_admin_decide"("p_design" "text", "p_approve" boolean, "p_remarks" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_design_admin_decide"("p_design" "text", "p_approve" boolean, "p_remarks" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."marketing_design_admin_decide"("p_design" "text", "p_approve" boolean, "p_remarks" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_design_before_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_design_before_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_log"("p_req" "text", "p_by" "text", "p_event" "text", "p_notice" "text", "p_source" "text", "p_tone" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_log"("p_req" "text", "p_by" "text", "p_event" "text", "p_notice" "text", "p_source" "text", "p_tone" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_low_stock_trigger"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_low_stock_trigger"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_refresh_alerts"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_refresh_alerts"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."marketing_refresh_alerts"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_req_after_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_req_after_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_req_after_update"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_req_after_update"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_req_before_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_req_before_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_save_design"("p" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_save_design"("p" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."marketing_save_design"("p" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_submit_requisition"("p_project" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_submit_requisition"("p_project" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."marketing_submit_requisition"("p_project" "text", "p_reason" "text", "p_needed_by" "date", "p_items" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."marketing_touch"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."marketing_touch"() TO "service_role";



GRANT ALL ON FUNCTION "public"."my_department"() TO "anon";
GRANT ALL ON FUNCTION "public"."my_department"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."my_department"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."procurement_prepare_request"("p_id" bigint, "p_supplier" bigint, "p_total" numeric, "p_expected" "date", "p_notes" "text", "p_submit" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."procurement_prepare_request"("p_id" bigint, "p_supplier" bigint, "p_total" numeric, "p_expected" "date", "p_notes" "text", "p_submit" boolean) TO "service_role";
GRANT ALL ON FUNCTION "public"."procurement_prepare_request"("p_id" bigint, "p_supplier" bigint, "p_total" numeric, "p_expected" "date", "p_notes" "text", "p_submit" boolean) TO "authenticated";



REVOKE ALL ON FUNCTION "public"."procurement_submission_guard"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."procurement_submission_guard"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."purchase_admin_decide"("p_id" bigint, "p_approve" boolean, "p_note" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."purchase_admin_decide"("p_id" bigint, "p_approve" boolean, "p_note" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."purchase_admin_decide"("p_id" bigint, "p_approve" boolean, "p_note" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."purchase_set_status"("p_id" bigint, "p_status" "text", "p_delivered_qty" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."purchase_set_status"("p_id" bigint, "p_status" "text", "p_delivered_qty" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."purchase_set_status"("p_id" bigint, "p_status" "text", "p_delivered_qty" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."purchasing_after_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."purchasing_after_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."purchasing_after_update"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."purchasing_after_update"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."purchasing_before_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."purchasing_before_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_admin_decide"("p_source" "text", "p_source_id" "text", "p_decision" "text", "p_remarks" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_admin_decide"("p_source" "text", "p_source_id" "text", "p_decision" "text", "p_remarks" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_admin_decide"("p_source" "text", "p_source_id" "text", "p_decision" "text", "p_remarks" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_can_view"("p_department" "text", "p_submitted_by" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."rw_can_view"("p_department" "text", "p_submitted_by" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_can_view"("p_department" "text", "p_submitted_by" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_create_po"("p_pr_id" bigint, "p_supplier_id" bigint, "p_total" numeric, "p_expected" "date") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_create_po"("p_pr_id" bigint, "p_supplier_id" bigint, "p_total" numeric, "p_expected" "date") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_create_po"("p_pr_id" bigint, "p_supplier_id" bigint, "p_total" numeric, "p_expected" "date") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_delivery_action"("p_delivery_id" bigint, "p_action" "text", "p_date" "date", "p_qty" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_delivery_action"("p_delivery_id" bigint, "p_action" "text", "p_date" "date", "p_qty" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_delivery_action"("p_delivery_id" bigint, "p_action" "text", "p_date" "date", "p_qty" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_dept"() TO "anon";
GRANT ALL ON FUNCTION "public"."rw_dept"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_dept"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_finance_decide"("p_pr_id" bigint, "p_decision" "text", "p_remarks" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_finance_decide"("p_pr_id" bigint, "p_decision" "text", "p_remarks" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_finance_decide"("p_pr_id" bigint, "p_decision" "text", "p_remarks" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_force_pending"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_force_pending"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_forward_shortage"("p_source" "text", "p_req" "text", "p_item_id" bigint, "p_qty" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_forward_shortage"("p_source" "text", "p_req" "text", "p_item_id" bigint, "p_qty" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_forward_shortage"("p_source" "text", "p_req" "text", "p_item_id" bigint, "p_qty" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_guard_decision"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_guard_decision"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_guard_delivery"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_guard_delivery"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_guard_po"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_guard_po"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_guard_pr"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_guard_pr"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_guard_release"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_guard_release"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_inspect_delivery"("p_delivery_id" bigint, "p_received" integer, "p_damaged" integer, "p_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_inspect_delivery"("p_delivery_id" bigint, "p_received" integer, "p_damaged" integer, "p_notes" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_inspect_delivery"("p_delivery_id" bigint, "p_received" integer, "p_damaged" integer, "p_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_inventory_confirm"("p_req" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_inventory_confirm"("p_req" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_inventory_confirm"("p_req" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_is_admin"() TO "anon";
GRANT ALL ON FUNCTION "public"."rw_is_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_is_admin"() TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_is_finance"() TO "anon";
GRANT ALL ON FUNCTION "public"."rw_is_finance"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_is_finance"() TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_is_inventory"() TO "anon";
GRANT ALL ON FUNCTION "public"."rw_is_inventory"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_is_inventory"() TO "service_role";



GRANT ALL ON FUNCTION "public"."rw_is_procurement"() TO "anon";
GRANT ALL ON FUNCTION "public"."rw_is_procurement"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_is_procurement"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_item_incoming"("p_source" "text", "p_req" "text", "p_sku" "text", "p_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_item_incoming"("p_source" "text", "p_req" "text", "p_sku" "text", "p_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_log_stage"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_log_stage"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_logistics_after_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_logistics_after_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_mark_overdue_deliveries"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_mark_overdue_deliveries"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_mark_overdue_deliveries"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_marketing_after_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_marketing_after_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_refresh_po_status"("p_po" bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_refresh_po_status"("p_po" bigint) TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_release_items"("p_req" "text", "p_lines" "jsonb", "p_request_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_release_items"("p_req" "text", "p_lines" "jsonb", "p_request_key" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_release_items"("p_req" "text", "p_lines" "jsonb", "p_request_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_release_logistics"("p_req" bigint, "p_lines" "jsonb", "p_request_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_release_logistics"("p_req" bigint, "p_lines" "jsonb", "p_request_key" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_release_logistics"("p_req" bigint, "p_lines" "jsonb", "p_request_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_requisition_supply"("p_source" "text", "p_req" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_requisition_supply"("p_source" "text", "p_req" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_requisition_supply"("p_source" "text", "p_req" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_requisition_timeline"("p_workflow_id" bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_requisition_timeline"("p_workflow_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_requisition_timeline"("p_workflow_id" bigint) TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_resolve_discrepancy"("p_id" bigint, "p_resolution" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_resolve_discrepancy"("p_id" bigint, "p_resolution" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."rw_resolve_discrepancy"("p_id" bigint, "p_resolution" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_sync_status"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_sync_status"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."rw_touch"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rw_touch"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."set_code"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."set_code"() TO "service_role";


















GRANT ALL ON SEQUENCE "public"."del_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."del_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."del_seq" TO "service_role";



GRANT ALL ON TABLE "public"."deliveries" TO "anon";
GRANT ALL ON TABLE "public"."deliveries" TO "authenticated";
GRANT ALL ON TABLE "public"."deliveries" TO "service_role";



GRANT UPDATE("actual_received_qty") ON TABLE "public"."deliveries" TO "authenticated";



GRANT UPDATE("accepted_qty") ON TABLE "public"."deliveries" TO "authenticated";



GRANT UPDATE("damaged_qty") ON TABLE "public"."deliveries" TO "authenticated";



GRANT UPDATE("missing_qty") ON TABLE "public"."deliveries" TO "authenticated";



GRANT UPDATE("inspection_notes") ON TABLE "public"."deliveries" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."deliveries_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."deliveries_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."deliveries_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."delivery_discrepancies" TO "anon";
GRANT ALL ON TABLE "public"."delivery_discrepancies" TO "authenticated";
GRANT ALL ON TABLE "public"."delivery_discrepancies" TO "service_role";



GRANT ALL ON SEQUENCE "public"."delivery_discrepancies_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."delivery_discrepancies_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."delivery_discrepancies_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."department_budgets" TO "authenticated";
GRANT ALL ON TABLE "public"."department_budgets" TO "service_role";



GRANT ALL ON SEQUENCE "public"."department_budgets_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."department_budgets_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."department_budgets_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."dsc_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."dsc_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."dsc_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."exp_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."exp_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."exp_seq" TO "service_role";



GRANT ALL ON TABLE "public"."expenses" TO "authenticated";
GRANT ALL ON TABLE "public"."expenses" TO "service_role";



GRANT ALL ON SEQUENCE "public"."expenses_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."expenses_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."expenses_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."inventory_in_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_in_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_in_seq" TO "service_role";



GRANT ALL ON TABLE "public"."inventory_movements" TO "service_role";
GRANT SELECT ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("type") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("sku") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("qty") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("movement_date") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("party") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("reason") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("reference") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT INSERT("notes") ON TABLE "public"."inventory_movements" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."inventory_movements_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_movements_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_movements_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."inventory_out_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_out_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_out_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."inventory_pr_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_pr_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_pr_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."inventory_product_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_product_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_product_seq" TO "service_role";



GRANT ALL ON TABLE "public"."inventory_products" TO "service_role";
GRANT SELECT ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("supplier"),UPDATE("supplier") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("category"),UPDATE("category") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("location"),UPDATE("location") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("unit"),UPDATE("unit") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("min_level"),UPDATE("min_level") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT INSERT("unit_cost"),UPDATE("unit_cost") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT UPDATE("updated_at") ON TABLE "public"."inventory_products" TO "authenticated";



GRANT ALL ON TABLE "public"."inventory_purchase_requests" TO "service_role";
GRANT SELECT ON TABLE "public"."inventory_purchase_requests" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."inventory_purchase_requests_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_purchase_requests_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_purchase_requests_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."inventory_purchase_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."inventory_purchase_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."inventory_purchase_seq" TO "service_role";



GRANT ALL ON TABLE "public"."inventory_release_keys" TO "service_role";



GRANT ALL ON TABLE "public"."inventory_requisition_checks" TO "service_role";
GRANT SELECT ON TABLE "public"."inventory_requisition_checks" TO "authenticated";



GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."logistics_requisition_items" TO "anon";
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."logistics_requisition_items" TO "authenticated";
GRANT ALL ON TABLE "public"."logistics_requisition_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."logistics_requisition_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."logistics_requisition_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."logistics_requisition_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."logistics_requisitions" TO "anon";
GRANT ALL ON TABLE "public"."logistics_requisitions" TO "authenticated";
GRANT ALL ON TABLE "public"."logistics_requisitions" TO "service_role";



GRANT ALL ON SEQUENCE "public"."logistics_requisitions_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."logistics_requisitions_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."logistics_requisitions_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."lrq_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."lrq_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."lrq_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_design_files" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_design_files" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."marketing_design_files_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_design_files_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_design_files_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_design_materials" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_design_materials" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."marketing_design_materials_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_design_materials_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_design_materials_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."marketing_design_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_design_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_design_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_designs" TO "service_role";
GRANT SELECT,DELETE ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT UPDATE("status") ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT UPDATE("returned") ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT UPDATE("admin_remarks") ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT UPDATE("inventory_check") ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT UPDATE("sent_to_purchasing") ON TABLE "public"."marketing_designs" TO "authenticated";



GRANT ALL ON TABLE "public"."marketing_notifications" TO "service_role";
GRANT SELECT,DELETE ON TABLE "public"."marketing_notifications" TO "authenticated";



GRANT UPDATE("is_read") ON TABLE "public"."marketing_notifications" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."marketing_notifications_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_notifications_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_notifications_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."marketing_req_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_req_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_req_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_requisition_events" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_requisition_events" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."marketing_requisition_events_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_requisition_events_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_requisition_events_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_requisition_items" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_requisition_items" TO "authenticated";



GRANT UPDATE("released") ON TABLE "public"."marketing_requisition_items" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."marketing_requisition_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."marketing_requisition_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."marketing_requisition_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."marketing_requisitions" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_requisitions" TO "authenticated";



GRANT UPDATE("status") ON TABLE "public"."marketing_requisitions" TO "authenticated";



GRANT UPDATE("remarks") ON TABLE "public"."marketing_requisitions" TO "authenticated";



GRANT UPDATE("inventory_confirmed") ON TABLE "public"."marketing_requisitions" TO "authenticated";



GRANT ALL ON TABLE "public"."marketing_settings" TO "service_role";
GRANT SELECT ON TABLE "public"."marketing_settings" TO "authenticated";



GRANT INSERT("user_id"),UPDATE("user_id") ON TABLE "public"."marketing_settings" TO "authenticated";



GRANT INSERT("project_notifications"),UPDATE("project_notifications") ON TABLE "public"."marketing_settings" TO "authenticated";



GRANT ALL ON TABLE "public"."marketing_stock_alerts" TO "service_role";



GRANT ALL ON SEQUENCE "public"."po_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."po_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."po_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."pr_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."pr_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."pr_seq" TO "service_role";



GRANT ALL ON TABLE "public"."procurement_preparation_history" TO "service_role";



GRANT ALL ON SEQUENCE "public"."procurement_preparation_history_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."procurement_preparation_history_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."procurement_preparation_history_id_seq" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."profiles" TO "service_role";



GRANT UPDATE("username") ON TABLE "public"."profiles" TO "authenticated";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."purchase_orders" TO "anon";
GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."purchase_orders" TO "authenticated";
GRANT ALL ON TABLE "public"."purchase_orders" TO "service_role";



GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."purchase_requests" TO "anon";
GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."purchase_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."purchase_requests" TO "service_role";



GRANT ALL ON SEQUENCE "public"."purchase_requests_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."purchase_requests_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."purchase_requests_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."purchasing_req_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."purchasing_req_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."purchasing_req_seq" TO "service_role";



GRANT ALL ON TABLE "public"."purchasing_requests" TO "service_role";
GRANT SELECT ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("design_id") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("sku") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("product_name") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("unit") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("qty") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT UPDATE("status") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT UPDATE("in_inventory") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT INSERT("note"),UPDATE("note") ON TABLE "public"."purchasing_requests" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."rcp_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."rcp_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."rcp_seq" TO "service_role";



GRANT ALL ON TABLE "public"."receipts" TO "anon";
GRANT ALL ON TABLE "public"."receipts" TO "authenticated";
GRANT ALL ON TABLE "public"."receipts" TO "service_role";



GRANT ALL ON SEQUENCE "public"."receipts_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."receipts_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."receipts_id_seq" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."requisition_approvals" TO "authenticated";
GRANT ALL ON TABLE "public"."requisition_approvals" TO "service_role";



GRANT ALL ON SEQUENCE "public"."requisition_approvals_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."requisition_approvals_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."requisition_approvals_id_seq" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."requisition_releases" TO "authenticated";
GRANT ALL ON TABLE "public"."requisition_releases" TO "service_role";



GRANT ALL ON SEQUENCE "public"."requisition_releases_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."requisition_releases_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."requisition_releases_id_seq" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."requisition_status_history" TO "authenticated";
GRANT ALL ON TABLE "public"."requisition_status_history" TO "service_role";



GRANT ALL ON SEQUENCE "public"."requisition_status_history_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."requisition_status_history_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."requisition_status_history_id_seq" TO "service_role";



GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."requisition_workflow" TO "authenticated";
GRANT ALL ON TABLE "public"."requisition_workflow" TO "service_role";



GRANT ALL ON SEQUENCE "public"."requisition_workflow_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."requisition_workflow_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."requisition_workflow_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."sup_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."sup_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."sup_seq" TO "service_role";



GRANT ALL ON TABLE "public"."suppliers" TO "anon";
GRANT ALL ON TABLE "public"."suppliers" TO "authenticated";
GRANT ALL ON TABLE "public"."suppliers" TO "service_role";



GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."v_admin_requisitions" TO "authenticated";
GRANT ALL ON TABLE "public"."v_admin_requisitions" TO "service_role";



GRANT ALL ON TABLE "public"."v_purchase_costs" TO "authenticated";
GRANT ALL ON TABLE "public"."v_purchase_costs" TO "service_role";



GRANT ALL ON TABLE "public"."v_department_budgets" TO "authenticated";
GRANT ALL ON TABLE "public"."v_department_budgets" TO "service_role";



GRANT ALL ON TABLE "public"."v_finance_purchase_requests" TO "anon";
GRANT ALL ON TABLE "public"."v_finance_purchase_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."v_finance_purchase_requests" TO "service_role";



GRANT ALL ON TABLE "public"."v_requisition_procurement" TO "authenticated";
GRANT ALL ON TABLE "public"."v_requisition_procurement" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";































