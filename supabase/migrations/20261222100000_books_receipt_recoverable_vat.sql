drop policy if exists books_receipts_member on public.books_receipts;
drop policy if exists books_receipts_member_select on public.books_receipts;
create policy books_receipts_member_select on public.books_receipts for select
  using (organization_id in (select public.user_books_organization_ids()));

drop policy if exists books_receipts_member_insert on public.books_receipts;
create policy books_receipts_member_insert on public.books_receipts for insert
  with check (
    organization_id in (select public.user_books_organization_ids())
    and uploaded_by = auth.uid()
    and status = 'pending'
  );

drop function if exists public.approve_books_receipt(uuid, text, date, char, numeric, numeric);

create or replace function public.approve_books_receipt(
  p_receipt_id uuid,
  p_description text,
  p_expense_date date,
  p_currency_code char(3),
  p_amount numeric,
  p_tax_amount numeric,
  p_vat_recoverable boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  receipt public.books_receipts;
  new_expense_id uuid;
begin
  select * into receipt
    from public.books_receipts
   where id = p_receipt_id
     and organization_id in (select public.user_books_organization_ids())
   for update;

  if not found then
    raise exception 'Receipt not found';
  end if;
  if receipt.status <> 'ready' then
    raise exception 'Receipt is not ready for approval';
  end if;

  insert into public.books_expenses (
    organization_id, description, expense_date, currency_code, amount, tax_amount, vat_recoverable, receipt_url
  ) values (
    receipt.organization_id, p_description, p_expense_date, p_currency_code, p_amount, p_tax_amount,
    coalesce(p_vat_recoverable, false) and exists (
      select 1
        from public.books_organizations organization
       where organization.id = receipt.organization_id
         and organization.vat_registered
    ),
    receipt.receipt_url
  )
  returning id into new_expense_id;

  update public.books_receipts
     set status = 'approved',
         expense_id = new_expense_id
   where id = receipt.id;

  return new_expense_id;
end;
$$;

revoke all on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean) from public, anon;
grant execute on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean) to authenticated;
