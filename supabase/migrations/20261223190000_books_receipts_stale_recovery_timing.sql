create or replace function public.fail_stale_books_receipts()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  failed_count integer;
begin
  with failed as (
    update public.books_receipts
       set status = 'failed',
           error_message = 'Receipt reading did not finish. Upload it again.'
     where status in ('pending', 'processing')
       and status_updated_at < now() - interval '6 minutes'
    returning id
  )
  select count(*) into failed_count from failed;

  return failed_count;
end;
$$;

revoke all on function public.fail_stale_books_receipts() from public, anon, authenticated;

select cron.unschedule(jobid)
from cron.job
where jobname = 'books-receipts-stale-recovery';

select cron.schedule(
  'books-receipts-stale-recovery',
  '* * * * *',
  $$select public.fail_stale_books_receipts();$$
);
