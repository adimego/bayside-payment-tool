-- Pin search_path on the immutable archive helpers.

create or replace function private.quote_matches_vehicle(p_stock text, p_vin text, p_quote_stock text, p_quote_vehicle jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    (
      coalesce(btrim(p_quote_stock), '') <> ''
      and upper(btrim(p_quote_stock)) = upper(btrim(coalesce(p_stock, '')))
    )
    or (
      coalesce(btrim(p_vin), '') <> ''
      and coalesce(btrim(p_quote_vehicle ->> 'vin'), '') <> ''
      and upper(btrim(p_vin)) = upper(btrim(p_quote_vehicle ->> 'vin'))
    );
$$;

create or replace function private.recon_left_reason(p_exit text, p_archived_at timestamptz, p_stage text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_exit is not distinct from 'wholesale' then 'Wholesale'
    when p_archived_at is not null and p_stage = 'Frontline Ready' then 'Sold'
    when p_archived_at is not null then 'Left inventory'
    else null
  end;
$$;
