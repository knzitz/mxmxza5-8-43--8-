alter table public.books_expenses
  add column if not exists total_override_reason text;

drop function if exists public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, boolean);

create or replace function public.approve_books_receipt(
  p_receipt_id uuid,
  p_description text,
  p_expense_date date,
  p_currency_code char(3),
  p_amount numeric,
  p_tax_amount numeric,
  p_vat_recoverable boolean,
  p_total_override boolean,
  p_total_override_reason text,
  p_date_not_on_receipt boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  receipt public.books_receipts;
  new_expense_id uuid;
  approver_name text;
  override_reason text;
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

  override_reason := nullif(trim(coalesce(p_total_override_reason, '')), '');
  if coalesce(p_total_override, false) and override_reason is null then
    raise exception 'A reason is required to approve a receipt whose total differs from the receipt';
  end if;

  select coalesce(
           nullif(trim(concat_ws(' ', profile.first_name, profile.last_name)), ''),
           profile.email,
           auth_user.email
         )
    into approver_name
    from auth.users auth_user
    left join public.user_profiles profile on profile.user_id = auth_user.id
   where auth_user.id = auth.uid();

  insert into public.books_expenses (
    organization_id, description, expense_date, expense_at, currency_code, amount, tax_amount, vat_recoverable,
    receipt_url, approved_by, approved_by_name, receipt_total_override, total_override_reason, date_not_on_receipt
  ) values (
    receipt.organization_id, p_description, p_expense_date, now(), p_currency_code, p_amount, p_tax_amount,
    coalesce(p_vat_recoverable, false) and exists (
      select 1
        from public.books_organizations organization
       where organization.id = receipt.organization_id
         and organization.vat_registered
    ),
    receipt.receipt_url, auth.uid(), approver_name, coalesce(p_total_override, false),
    case when coalesce(p_total_override, false) then override_reason end,
    coalesce(p_date_not_on_receipt, false)
  )
  returning id into new_expense_id;

  update public.books_receipts
     set status = 'approved',
         expense_id = new_expense_id
   where id = receipt.id;

  return new_expense_id;
end;
$$;

revoke all on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, text, boolean) from public, anon;
grant execute on function public.approve_books_receipt(uuid, text, date, char, numeric, numeric, boolean, boolean, text, boolean) to authenticated;
