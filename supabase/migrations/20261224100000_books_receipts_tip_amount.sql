alter table public.books_receipts
  add column if not exists tip_amount numeric(20,4) check (tip_amount is null or tip_amount >= 0);
