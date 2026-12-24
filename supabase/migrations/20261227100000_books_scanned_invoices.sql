alter table public.books_receipts
  add column if not exists document_kind text not null default 'receipt'
    check (document_kind in ('receipt', 'supplier_invoice', 'sales_invoice')),
  add column if not exists invoice_number text,
  add column if not exists due_date date,
  add column if not exists invoice_id uuid references public.books_invoices(id) on delete restrict;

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
  if receipt.document_kind = 'sales_invoice' then
    raise exception 'Sales invoices are approved as invoices, not expenses';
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
    receipt_url, approved_by, approved_by_name, receipt_total_override, total_override_reason, date_not_on_receipt,
    payment_status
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
    coalesce(p_date_not_on_receipt, false),
    case when receipt.document_kind = 'supplier_invoice' then 'unpaid' else 'paid' end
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

create or replace function public.approve_books_sales_invoice(
  p_receipt_id uuid,
  p_invoice_number text,
  p_customer_name text,
  p_issue_date date,
  p_due_date date,
  p_currency_code char(3),
  p_subtotal numeric,
  p_tax_amount numeric,
  p_tax_rate_id uuid,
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
  invoice_row public.books_invoices;
  customer_id uuid;
  override_reason text;
  invoice_number_clean text := nullif(trim(coalesce(p_invoice_number, '')), '');
  customer_name_clean text := nullif(trim(coalesce(p_customer_name, '')), '');
  minor_units smallint;
  invoice_notes text;
begin
  select * into receipt
    from public.books_receipts
   where id = p_receipt_id
     and organization_id in (select public.user_books_organization_ids())
   for update;

  if not found then
    raise exception 'Document not found';
  end if;
  if receipt.document_kind <> 'sales_invoice' then
    raise exception 'Only sales invoices can be approved as invoices';
  end if;
  if receipt.status <> 'ready' then
    raise exception 'Document is not ready for approval';
  end if;
  if invoice_number_clean is null then
    raise exception 'An invoice number is required';
  end if;
  if customer_name_clean is null then
    raise exception 'A customer name is required';
  end if;

  override_reason := nullif(trim(coalesce(p_total_override_reason, '')), '');
  if coalesce(p_total_override, false) and override_reason is null then
    raise exception 'A reason is required to approve a document whose total differs from the document';
  end if;

  if exists (
    select 1 from public.books_invoices
     where organization_id = receipt.organization_id
       and invoice_number = invoice_number_clean
  ) then
    raise exception 'An invoice numbered % already exists', invoice_number_clean;
  end if;

  select contact.id into customer_id
    from public.books_contacts contact
   where contact.organization_id = receipt.organization_id
     and lower(contact.name) = lower(customer_name_clean)
     and contact.type in ('customer', 'both')
   order by contact.created_at
   limit 1;
  if customer_id is null then
    insert into public.books_contacts (organization_id, name, type)
    values (receipt.organization_id, customer_name_clean, 'customer')
    returning id into customer_id;
  end if;

  invoice_notes := array_to_string(array_remove(array[
    'Imported from a scanned sales invoice.',
    case when coalesce(p_total_override, false) then 'Total differs from the scanned invoice: ' || override_reason || '.' end,
    case when coalesce(p_date_not_on_receipt, false) then 'Issue date was not on the scanned invoice.' end
  ], null), ' ');

  insert into public.books_invoices (
    organization_id, contact_id, invoice_number, issue_date, due_date, currency_code,
    subtotal, tax_amount, tax_rate_id, status, notes, receipt_url, receipt_storage_key
  ) values (
    receipt.organization_id, customer_id, invoice_number_clean, p_issue_date, p_due_date, p_currency_code,
    p_subtotal, coalesce(p_tax_amount, 0), p_tax_rate_id, 'sent', invoice_notes, receipt.receipt_url, receipt.storage_key
  )
  returning * into invoice_row;

  minor_units := public.checkout_currency_minor_units(p_currency_code);
  if minor_units is null then
    raise exception 'Currency is not supported';
  end if;
  if abs(invoice_row.tax_amount - coalesce(p_tax_amount, 0)) > power(10::numeric, -minor_units) / 2 then
    raise exception 'The tax on the document (%) does not match the selected tax rate (%)', coalesce(p_tax_amount, 0), invoice_row.tax_amount;
  end if;

  insert into public.books_invoice_lines (invoice_id, organization_id, description, quantity, unit_price)
  values (invoice_row.id, receipt.organization_id, 'Invoice ' || invoice_number_clean, 1, p_subtotal);

  update public.books_receipts
     set status = 'approved',
         invoice_id = invoice_row.id
   where id = receipt.id;

  return invoice_row.id;
end;
$$;

revoke all on function public.approve_books_sales_invoice(uuid, text, text, date, date, char, numeric, numeric, uuid, boolean, text, boolean) from public, anon;
grant execute on function public.approve_books_sales_invoice(uuid, text, text, date, date, char, numeric, numeric, uuid, boolean, text, boolean) to authenticated;

create or replace function public.post_books_expense()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  journal_id uuid;
  expense_account_id uuid;
  input_vat_account_id uuid;
  credit_account_id uuid;
  credit_code text;
begin
  credit_code := case when new.payment_status = 'unpaid' then '2000' else '1000' end;
  if new.payment_status = 'unpaid' then
    insert into public.books_accounts (organization_id, code, name, type, is_system)
    values (new.organization_id, '2000', 'Accounts payable', 'liability', true)
    on conflict (organization_id, code) do nothing;
  end if;

  if not new.vat_recoverable or new.tax_amount <= 0 then
    perform public.post_books_journal_entry(
      new.organization_id,
      'expense',
      new.id,
      new.expense_date,
      'Expense: ' || new.description,
      '5000',
      credit_code,
      new.amount + new.tax_amount,
      new.currency_code,
      auth.uid()
    );
    return new;
  end if;

  insert into public.books_accounts (organization_id, code, name, type, is_system)
  values (new.organization_id, '1400', 'Input VAT recoverable', 'asset', true)
  on conflict (organization_id, code) do nothing;

  select id into expense_account_id from public.books_accounts
   where organization_id = new.organization_id and code = '5000' and type = 'expense';
  select id into input_vat_account_id from public.books_accounts
   where organization_id = new.organization_id and code = '1400' and type = 'asset';
  select id into credit_account_id from public.books_accounts
   where organization_id = new.organization_id and code = credit_code;
  if expense_account_id is null or input_vat_account_id is null or credit_account_id is null then
    raise exception 'Required Books account is missing';
  end if;

  insert into public.books_journal_transactions (
    organization_id, source_type, source_id, transaction_date, description, created_by
  ) values (
    new.organization_id, 'expense', new.id, new.expense_date, 'Expense: ' || new.description,
    coalesce(auth.uid(), (select owner_id from public.books_organizations where id = new.organization_id))
  )
  on conflict do nothing
  returning id into journal_id;
  if journal_id is null then return new; end if;

  insert into public.books_journal_lines (transaction_id, account_id, debit, currency_code)
  values
    (journal_id, expense_account_id, new.amount, new.currency_code),
    (journal_id, input_vat_account_id, new.tax_amount, new.currency_code);
  insert into public.books_journal_lines (transaction_id, account_id, credit, currency_code)
  values (journal_id, credit_account_id, new.amount + new.tax_amount, new.currency_code);
  return new;
end;
$$;
revoke all on function public.post_books_expense() from public, anon, authenticated;

create or replace function public.record_books_expense_payment(p_expense_id uuid, p_payment_date date)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  expense_row public.books_expenses%rowtype;
  journal_id uuid;
begin
  if p_payment_date is null then raise exception 'A payment date is required'; end if;

  select * into expense_row
    from public.books_expenses
   where id = p_expense_id
     and organization_id in (select public.user_books_organization_ids())
   for update;
  if not found then raise exception 'Bill not found'; end if;
  if expense_row.payment_status <> 'unpaid' then raise exception 'This bill is not awaiting payment'; end if;

  journal_id := public.post_books_journal_entry(
    expense_row.organization_id, 'expense_payment', expense_row.id, p_payment_date,
    'Payment for bill: ' || expense_row.description, '2000', '1000',
    expense_row.amount + expense_row.tax_amount, expense_row.currency_code, auth.uid()
  );

  update public.books_expenses
     set payment_status = 'paid'
   where id = expense_row.id;

  return journal_id;
end;
$$;
revoke all on function public.record_books_expense_payment(uuid, date) from public, anon;
grant execute on function public.record_books_expense_payment(uuid, date) to authenticated;

create or replace function public.post_books_sales_invoice_recognition()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  journal_id uuid;
  receivable_id uuid;
  revenue_id uuid;
  vat_payable_id uuid;
  other_charges_id uuid;
begin
  if new.status not in ('sent', 'overdue', 'paid') then return new; end if;
  if tg_op = 'UPDATE' and old.status <> 'draft' then return new; end if;
  if new.invoice_number ~ '^(HOTEL|MENU|EVENT|TASK)-' then return new; end if;
  if new.subtotal + new.tax_amount + new.other_charges <= 0 then return new; end if;

  insert into public.books_accounts (organization_id, code, name, type, is_system)
  values
    (new.organization_id, '1100', 'Accounts receivable', 'asset', true),
    (new.organization_id, '2100', 'VAT payable', 'liability', true),
    (new.organization_id, '4000', 'Sales revenue', 'income', true)
  on conflict (organization_id, code) do nothing;
  if new.other_charges > 0 then
    insert into public.books_accounts (organization_id, code, name, type, is_system)
    values (new.organization_id, '2300', 'Service fees and tips payable', 'liability', true)
    on conflict (organization_id, code) do nothing;
  end if;

  select id into receivable_id from public.books_accounts
   where organization_id = new.organization_id and code = '1100' and type = 'asset';
  select id into revenue_id from public.books_accounts
   where organization_id = new.organization_id and code = '4000' and type = 'income';
  select id into vat_payable_id from public.books_accounts
   where organization_id = new.organization_id and code = '2100' and type = 'liability';
  select id into other_charges_id from public.books_accounts
   where organization_id = new.organization_id and code = '2300' and type = 'liability';
  if receivable_id is null or revenue_id is null or vat_payable_id is null
     or (new.other_charges > 0 and other_charges_id is null) then
    raise exception 'Required Books accounts are missing for the sales invoice';
  end if;

  insert into public.books_journal_transactions (organization_id, source_type, source_id, transaction_date, description, created_by)
  values (
    new.organization_id, 'sales_invoice_recognition', new.id, new.issue_date,
    'Recognize sales invoice ' || new.invoice_number,
    coalesce(auth.uid(), (select owner_id from public.books_organizations where id = new.organization_id))
  )
  on conflict do nothing
  returning id into journal_id;
  if journal_id is null then return new; end if;

  insert into public.books_journal_lines (transaction_id, account_id, debit, currency_code)
  values (journal_id, receivable_id, new.subtotal + new.tax_amount + new.other_charges, new.currency_code);
  if new.subtotal > 0 then
    insert into public.books_journal_lines (transaction_id, account_id, credit, currency_code)
    values (journal_id, revenue_id, new.subtotal, new.currency_code);
  end if;
  if new.tax_amount > 0 then
    insert into public.books_journal_lines (transaction_id, account_id, credit, currency_code)
    values (journal_id, vat_payable_id, new.tax_amount, new.currency_code);
  end if;
  if new.other_charges > 0 then
    insert into public.books_journal_lines (transaction_id, account_id, credit, currency_code)
    values (journal_id, other_charges_id, new.other_charges, new.currency_code);
  end if;
  return new;
end;
$$;
revoke all on function public.post_books_sales_invoice_recognition() from public, anon, authenticated;

drop trigger if exists books_invoice_issue_recognition on public.books_invoices;
create trigger books_invoice_issue_recognition
after insert or update of status on public.books_invoices
for each row execute function public.post_books_sales_invoice_recognition();
