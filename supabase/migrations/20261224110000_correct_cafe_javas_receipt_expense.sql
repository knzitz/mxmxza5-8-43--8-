do $$
declare
  matches integer;
  original_expense public.books_expenses%rowtype;
  target_receipt public.books_receipts%rowtype;
  original_transaction_id uuid;
  reversal_transaction_id uuid;
  corrected_expense_id uuid;
begin
  select count(*) into matches
    from public.books_receipts receipt
    join public.books_expenses expense on expense.id = receipt.expense_id
   where receipt.status = 'approved'
     and receipt.vendor = 'CAFE JAVAS'
     and receipt.total_amount = 56500
     and expense.amount = 48500
     and expense.tax_amount = 222
     and expense.payment_status = 'paid';

  if matches = 0 then
    raise notice 'No CAFE JAVAS receipt expense matched the correction; nothing changed';
    return;
  end if;
  if matches > 1 then raise exception 'More than one CAFE JAVAS receipt expense matches the correction'; end if;

  select expense.* into original_expense
    from public.books_expenses expense
    join public.books_receipts receipt on receipt.expense_id = expense.id
   where receipt.status = 'approved'
     and receipt.vendor = 'CAFE JAVAS'
     and receipt.total_amount = 56500
     and expense.amount = 48500
     and expense.tax_amount = 222
     and expense.payment_status = 'paid';

  select * into target_receipt from public.books_receipts where expense_id = original_expense.id;

  select transaction.id into original_transaction_id
    from public.books_journal_transactions transaction
   where transaction.organization_id = original_expense.organization_id
     and transaction.source_type = 'expense'
     and transaction.source_id = original_expense.id;
  if original_transaction_id is null then raise exception 'Original journal for the CAFE JAVAS expense is missing'; end if;

  insert into public.books_journal_transactions (
    organization_id, source_type, source_id, transaction_date, description, created_by
  ) values (
    original_expense.organization_id, 'expense_refund', original_expense.id, current_date,
    'Correction reversal: ' || original_expense.description,
    (select owner_id from public.books_organizations where id = original_expense.organization_id)
  )
  returning id into reversal_transaction_id;

  insert into public.books_journal_lines (transaction_id, account_id, debit, credit, currency_code, exchange_rate)
  select reversal_transaction_id, line.account_id, line.credit, line.debit, line.currency_code, line.exchange_rate
    from public.books_journal_lines line
   where line.transaction_id = original_transaction_id;

  update public.books_expenses set payment_status = 'refunded' where id = original_expense.id;

  insert into public.books_expenses (
    organization_id, description, expense_date, currency_code, amount, tax_amount, vat_recoverable, receipt_url, payment_status
  ) values (
    original_expense.organization_id, original_expense.description, original_expense.expense_date,
    original_expense.currency_code, 56500, 0, false, original_expense.receipt_url, 'paid'
  )
  returning id into corrected_expense_id;

  update public.books_receipts set expense_id = corrected_expense_id where id = target_receipt.id;
end;
$$;
