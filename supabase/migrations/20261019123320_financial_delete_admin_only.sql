-- The remaining legacy policy permitted an athlete to delete their own charge.
-- Admin-specific DELETE policies continue to authorize club administrators.
alter policy "Enable delete for owner or admin"
  on public.financial_records using (false);
