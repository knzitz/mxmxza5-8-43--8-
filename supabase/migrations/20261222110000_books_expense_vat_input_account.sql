begin;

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
  cash_account_id uuid;
begin
  if not new.vat_recoverable or new.tax_amount <= 0 then
    perform public.post_books_journal_entry(
      new.organization_id,
      'expense',
      new.id,
      new.expense_date,
      'Expense: ' || new.description,
      '5000',
      '1000',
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
  select id into cash_account_id from public.books_accounts
   where organization_id = new.organization_id and code = '1000' and type = 'asset';
  if expense_account_id is null or input_vat_account_id is null or cash_account_id is null then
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
  values (journal_id, cash_account_id, new.amount + new.tax_amount, new.currency_code);
  return new;
end;
$$;
revoke all on function public.post_books_expense() from public, anon, authenticated;

commit;
