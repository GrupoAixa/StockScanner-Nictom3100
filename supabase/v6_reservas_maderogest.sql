-- ============================================================
-- StockScanner — v6: RESERVAS de stock para obras de MaderoGest
-- Ejecutar completo en: Supabase Dashboard → SQL Editor → New query → Run
--
-- Cómo funciona:
--   · Cuando en MaderoGest un material de una obra queda "En stock" vinculado a un
--     producto del pañol, se crea una reserva (estado "activa") con la cantidad y el
--     nombre de la obra. El stock físico NO cambia; lo reservado se descuenta del
--     "disponible" que se muestra en el Inventario y en las alertas.
--   · Cuando la obra se marca como entregada en MaderoGest, la reserva pasa a
--     "consumida" y recién ahí se descuenta del stock, con un movimiento de SALIDA
--     (usuario "MaderoGest") que queda en el Historial.
--   · Si la obra vuelve a "sin entregar", lo descontado se devuelve con una ENTRADA.
--
-- Las reservas solo las escribe MaderoGest (desde su servidor, con la clave de servicio).
-- Los usuarios de StockScanner las pueden ver, no editarlas.
--
-- No borra ni cambia datos existentes. Se puede ejecutar más de una vez sin problema.
-- ============================================================

create table if not exists public.reservas (
    id              bigint generated always as identity primary key,
    material_id     text unique not null,        -- "<id de la lista>:<id del material>" en MaderoGest
    lista_id        text,
    obra_id         text,                        -- entrega de MaderoGest
    obra_nombre     text default '',
    codigo          text not null,               -- producto del pañol
    producto_nombre text default '',
    cantidad        integer not null check (cantidad > 0),
    estado          text not null default 'activa' check (estado in ('activa', 'consumida')),
    creado          timestamptz default now(),
    actualizado     timestamptz default now(),
    consumida_en    timestamptz
);
create index if not exists idx_reservas_codigo on public.reservas (codigo);

alter table public.reservas enable row level security;
drop policy if exists "auth select reservas" on public.reservas;
create policy "auth select reservas" on public.reservas
    for select using (auth.role() = 'authenticated');
-- (sin policies de insert/update/delete: solo las toca la función de abajo)

alter table public.reservas replica identity full;
do $$ begin
  alter publication supabase_realtime add table public.reservas;
exception when duplicate_object then null; end $$;

-- ── Mueve stock y deja el movimiento en el Historial ─────────────────────
create or replace function public.mg_mover_stock(p_codigo text, p_delta integer, p_nota text)
returns void language plpgsql set search_path = public as $$
declare
  prev integer;
begin
  if p_delta = 0 then return; end if;
  select stock into prev from productos where codigo = p_codigo for update;
  if not found then return; end if;   -- el producto ya no existe en el pañol
  update productos set stock = prev + p_delta where codigo = p_codigo;
  insert into movimientos (codigo, tipo, cantidad, stock_prev, stock_post, nota, usuario, fecha)
  values (p_codigo, case when p_delta < 0 then 'salida' else 'entrada' end, abs(p_delta),
          prev, prev + p_delta, p_nota, 'MaderoGest', now() at time zone 'utc');
end $$;

-- ── Concilia las reservas con lo que hay en MaderoGest ───────────────────
--   deseadas: [{material_id, lista_id, obra_id, obra_nombre, codigo, producto_nombre, cantidad, estado}]
--             (estado "activa" = reservado; "consumida" = la obra ya se entregó)
--   listas_vivas: listas de materiales que existen en MaderoGest
--   listas_terminadas: listas cuya obra ya está entregada (lo consumido ahí no se toca más)
-- Lo consumido de listas que ya no existen (obra eliminada) tampoco se devuelve: ese material se usó.
create or replace function public.maderogest_conciliar(deseadas jsonb, listas_vivas text[], listas_terminadas text[])
returns jsonb language plpgsql set search_path = public as $$
declare
  r     record;
  d     jsonb;
  est   text;
  cant  integer;
  n_res integer := 0; n_lib integer := 0; n_cons integer := 0; n_dev integer := 0;
begin
  perform pg_advisory_xact_lock(hashtext('maderogest_reservas'));

  for r in select * from reservas order by id loop
    select e.v into d from jsonb_array_elements(deseadas) as e(v) where e.v->>'material_id' = r.material_id limit 1;

    if d is null then
      if r.estado = 'activa' then
        delete from reservas where id = r.id; n_lib := n_lib + 1;
      elsif r.lista_id = any(listas_vivas) and not (r.lista_id = any(listas_terminadas)) then
        perform mg_mover_stock(r.codigo, r.cantidad, format('Devuelto: se quitó "%s" de la obra "%s" (MaderoGest)', r.producto_nombre, r.obra_nombre));
        delete from reservas where id = r.id; n_dev := n_dev + 1;
      end if;
      continue;
    end if;

    -- ya descontado de una obra entregada: queda como está
    if r.estado = 'consumida' and r.lista_id = any(listas_terminadas) then
      update reservas set obra_nombre = coalesce(d->>'obra_nombre', obra_nombre) where id = r.id and obra_nombre is distinct from d->>'obra_nombre';
      continue;
    end if;

    est  := r.estado;
    cant := (d->>'cantidad')::integer;
    if r.codigo is distinct from d->>'codigo' or r.cantidad <> cant then
      if est = 'consumida' then
        perform mg_mover_stock(r.codigo, r.cantidad, format('Devuelto: cambió el material de la obra "%s" (MaderoGest)', r.obra_nombre));
        n_dev := n_dev + 1;
      end if;
      update reservas set codigo = d->>'codigo', producto_nombre = coalesce(d->>'producto_nombre', ''), cantidad = cant,
             estado = 'activa', consumida_en = null, actualizado = now() where id = r.id;
      est := 'activa';
    end if;

    if est = 'activa' and d->>'estado' = 'consumida' then
      perform mg_mover_stock(d->>'codigo', -cant, format('Entrega de la obra "%s" (MaderoGest)', d->>'obra_nombre'));
      update reservas set estado = 'consumida', consumida_en = now(), actualizado = now() where id = r.id;
      n_cons := n_cons + 1;
    elsif est = 'consumida' and d->>'estado' = 'activa' then
      perform mg_mover_stock(d->>'codigo', cant, format('Devuelto: la obra "%s" volvió a figurar sin entregar (MaderoGest)', d->>'obra_nombre'));
      update reservas set estado = 'activa', consumida_en = null, actualizado = now() where id = r.id;
      n_dev := n_dev + 1;
    end if;

    update reservas set lista_id = d->>'lista_id', obra_id = d->>'obra_id', obra_nombre = coalesce(d->>'obra_nombre', ''),
           producto_nombre = coalesce(d->>'producto_nombre', '')
     where id = r.id and (lista_id, obra_id, obra_nombre, producto_nombre)
           is distinct from (d->>'lista_id', d->>'obra_id', coalesce(d->>'obra_nombre', ''), coalesce(d->>'producto_nombre', ''));
  end loop;

  -- reservas nuevas
  for d in select e.v from jsonb_array_elements(deseadas) as e(v)
            where not exists (select 1 from reservas where material_id = e.v->>'material_id') loop
    cant := (d->>'cantidad')::integer;
    insert into reservas (material_id, lista_id, obra_id, obra_nombre, codigo, producto_nombre, cantidad, estado)
    values (d->>'material_id', d->>'lista_id', d->>'obra_id', coalesce(d->>'obra_nombre', ''), d->>'codigo',
            coalesce(d->>'producto_nombre', ''), cant, 'activa');
    n_res := n_res + 1;
    if d->>'estado' = 'consumida' then
      perform mg_mover_stock(d->>'codigo', -cant, format('Entrega de la obra "%s" (MaderoGest)', d->>'obra_nombre'));
      update reservas set estado = 'consumida', consumida_en = now() where material_id = d->>'material_id';
      n_cons := n_cons + 1;
    end if;
  end loop;

  return jsonb_build_object('reservadas', n_res, 'liberadas', n_lib, 'descontadas', n_cons, 'devueltas', n_dev);
end $$;

-- Solo la clave de servicio (el servidor de MaderoGest) puede usar estas funciones
revoke all on function public.mg_mover_stock(text, integer, text) from public, anon, authenticated;
revoke all on function public.maderogest_conciliar(jsonb, text[], text[]) from public, anon, authenticated;
grant execute on function public.mg_mover_stock(text, integer, text) to service_role;
grant execute on function public.maderogest_conciliar(jsonb, text[], text[]) to service_role;
