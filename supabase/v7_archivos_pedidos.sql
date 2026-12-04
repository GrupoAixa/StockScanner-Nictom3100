-- ============================================================
-- StockScanner — v7: ARCHIVOS ADJUNTOS en pedidos (planos, fotos, PDF, DWG, STL…)
-- Ejecutar completo en: Supabase Dashboard → SQL Editor → New query → Run
-- (requiere haber corrido antes pedidos.sql, pedidos_v2.sql y v4_leo_edita_historial_pedidos.sql)
--
--   · Los archivos se guardan en Supabase Storage, en el bucket PRIVADO "pedidos-archivos"
--     (no es público: solo los usuarios logueados los pueden abrir, con links que vencen).
--   · La tabla public.pedido_archivos vincula cada archivo con su pedido.
--   · Cualquier usuario logueado puede subir archivos a cualquier pedido, en cualquier estado.
--   · Borrar un archivo: quien lo subió, Admin o Sergio.
--   · Subir y quitar archivos queda registrado en el historial de cambios del pedido.
--   · Límite: 50 MB por archivo (el máximo del plan gratuito de Supabase).
--
-- No borra ni cambia datos existentes. Se puede ejecutar más de una vez sin problema.
-- ============================================================

-- ── 1. Bucket privado para los archivos ───────────────────────────────────
insert into storage.buckets (id, name, public, file_size_limit)
values ('pedidos-archivos', 'pedidos-archivos', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists "pedidos archivos leer"  on storage.objects;
drop policy if exists "pedidos archivos subir" on storage.objects;
drop policy if exists "pedidos archivos borrar" on storage.objects;

create policy "pedidos archivos leer" on storage.objects
    for select to authenticated using (bucket_id = 'pedidos-archivos');
create policy "pedidos archivos subir" on storage.objects
    for insert to authenticated with check (bucket_id = 'pedidos-archivos');
-- Borrar: quien lo subió, o Admin/Sergio (también al borrar un pedido entero)
create policy "pedidos archivos borrar" on storage.objects
    for delete to authenticated using (
        bucket_id = 'pedidos-archivos'
        and (public.pedidos_es_admin() or owner_id = (select auth.uid())::text)
    );
-- Sin policy de update: un archivo subido no se pisa (se sube otro y se quita el viejo).

-- ── 2. Tabla que vincula archivos y pedidos ───────────────────────────────
create table if not exists public.pedido_archivos (
    id          bigint generated always as identity primary key,
    pedido_id   bigint not null references public.pedidos(id) on delete cascade,
    nombre      text   not null,              -- nombre original (con el que se descarga)
    path        text   not null unique,       -- ubicación dentro del bucket: <pedido_id>/<...>
    tipo        text   default '',            -- tipo MIME (image/png, application/pdf…)
    tamano      bigint default 0,             -- bytes
    subido_por  text   default '',
    subido_uid  uuid   default auth.uid(),
    fecha       timestamptz default now()
);
create index if not exists idx_pedido_archivos_pedido on public.pedido_archivos (pedido_id);

alter table public.pedido_archivos enable row level security;

drop policy if exists "auth select pedido_archivos" on public.pedido_archivos;
drop policy if exists "auth insert pedido_archivos" on public.pedido_archivos;
drop policy if exists "borrar pedido_archivos"      on public.pedido_archivos;
create policy "auth select pedido_archivos" on public.pedido_archivos
    for select using (auth.role() = 'authenticated');
create policy "auth insert pedido_archivos" on public.pedido_archivos
    for insert with check (auth.role() = 'authenticated');
create policy "borrar pedido_archivos" on public.pedido_archivos
    for delete using (public.pedidos_es_admin() or subido_uid = (select auth.uid()));
-- Sin policy de update a propósito.

-- Quién subió el archivo lo pone la base (no se puede falsear desde la web)
create or replace function public.pedido_archivos_autor()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.subido_uid := auth.uid();
  new.subido_por := public.pedidos_usuario_actual();
  new.fecha      := now();
  return new;
end $$;

drop trigger if exists trg_pedido_archivos_autor on public.pedido_archivos;
create trigger trg_pedido_archivos_autor before insert on public.pedido_archivos
    for each row execute function public.pedido_archivos_autor();

-- ── 3. Historial: "Subió archivo" / "Quitó archivo" ────────────────────────
create or replace function public.pedido_archivos_hist_trg()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  a public.pedido_archivos;
begin
  a := coalesce(new, old);
  -- el pedido se está borrando entero (cascade): ya quedó registrado "Borró"
  if not exists (select 1 from public.pedidos where id = a.pedido_id) then
    return a;
  end if;
  insert into public.pedidos_historial (pedido_id, usuario, accion, detalle)
  values (a.pedido_id, public.pedidos_usuario_actual(),
          case when tg_op = 'INSERT' then 'Subió archivo' else 'Quitó archivo' end,
          a.nombre || format(' (%s KB)', ceil(coalesce(a.tamano, 0) / 1024.0)::bigint));
  return a;
end $$;

drop trigger if exists trg_pedido_archivos_hist on public.pedido_archivos;
create trigger trg_pedido_archivos_hist after insert or delete on public.pedido_archivos
    for each row execute function public.pedido_archivos_hist_trg();

-- ── 4. Realtime (que todos vean los archivos nuevos al instante) ──────────
alter table public.pedido_archivos replica identity full;
do $$
begin
  begin alter publication supabase_realtime add table public.pedido_archivos; exception when duplicate_object then null; end;
end $$;

-- Verificación:
-- select id, public, file_size_limit from storage.buckets where id = 'pedidos-archivos';
-- select * from public.pedido_archivos order by fecha desc limit 20;
