-- ═══════════════════════════════════════════════════════════════════════════
-- GasWatch Pro — Supabase Database Schema v2
-- Run this entire file in: Supabase Dashboard → SQL Editor → New Query
-- ═══════════════════════════════════════════════════════════════════════════
--
-- UPGRADE NOTES (from v1):
--   • gas_levels rebuilt to capture all 4 DYP-L06 registers
--   • gas_leakages gets is_calibrating flag for MQ6 warmup period
--   • New device_status table for ESP32 heartbeat / online detection
--   • Analytics views updated to skip invalid sensor readings
-- ═══════════════════════════════════════════════════════════════════════════


-- ─── TABLE: gas_levels ────────────────────────────────────────────────────
-- Stores gas cylinder level readings from the DYP-L06 ultrasonic sensor.
-- The ESP32 inserts a row every 5 seconds.
--
-- ⚠️  If you already have real data in gas_levels, use ALTER TABLE ADD COLUMN
--     instead of DROP + CREATE to preserve existing rows.

drop table if exists gas_levels cascade;

create table gas_levels (
  id                    bigint generated always as identity primary key,

  -- Calculated fill percentage (0–100)
  level_percent         float  not null check (level_percent >= 0 and level_percent <= 100),

  -- DYP-L06 Register 0x0100 — filtered/averaged distance (mm)
  -- Renamed from raw_distance_mm. Stable reading used to compute level_percent.
  filtered_distance_mm  float,

  -- DYP-L06 Register 0x0101 — real-time single-shot distance (mm)
  -- Instantaneous reading; useful for spotting sudden distance jumps.
  realtime_distance_mm  float,

  -- DYP-L06 Register 0x0102 — internal temperature (°C)
  -- Sensor uses this for sound-speed self-correction. Shown on dashboard.
  temperature_c         float,

  -- DYP-L06 Register 0x0104 — echo signal strength (0–1500 mV)
  -- CRITICAL: 0 mV means sensor is unmounted or pointing at nothing.
  -- The error value 65533 mm always arrives with echo_strength ~0.
  echo_strength_mv      float  check (echo_strength_mv >= 0 and echo_strength_mv <= 1500),

  -- Derived validity flag: false when distance == 65533 or echo_strength == 0
  is_valid_reading      boolean not null default true,

  created_at            timestamptz default now() not null
);

alter table gas_levels enable row level security;

create policy "Public read — gas_levels"
  on gas_levels for select using (true);

create policy "Public insert — gas_levels"
  on gas_levels for insert with check (true);

create index if not exists idx_gas_levels_created_at
  on gas_levels (created_at desc);

create index if not exists idx_gas_levels_valid
  on gas_levels (is_valid_reading, created_at desc);


-- ─── TABLE: gas_leakages ──────────────────────────────────────────────────
create table if not exists gas_leakages (
  id              bigint generated always as identity primary key,
  severity        text   not null check (severity in ('safe', 'low', 'high')),
  raw_value       float,
  ppm_approx      float,

  -- True during first ~60s of ESP32 boot while MQ6 sensor heats up.
  is_calibrating  boolean not null default false,

  created_at      timestamptz default now() not null
);

alter table gas_leakages enable row level security;

create policy "Public read — gas_leakages"
  on gas_leakages for select using (true);

create policy "Public insert — gas_leakages"
  on gas_leakages for insert with check (true);

create index if not exists idx_gas_leakages_created_at
  on gas_leakages (created_at desc);

create index if not exists idx_gas_leakages_severity
  on gas_leakages (severity);


-- ─── TABLE: device_status ─────────────────────────────────────────────────
-- ESP32 posts a heartbeat row every 30 seconds.
-- React app marks device online/offline based on last heartbeat age.

create table if not exists device_status (
  id              bigint generated always as identity primary key,
  device_id       text   not null default 'esp32-main',
  ip_address      text,
  firmware_ver    text,
  tank_height_mm  float,
  uptime_sec      bigint,
  created_at      timestamptz default now() not null
);

alter table device_status enable row level security;

create policy "Public read — device_status"
  on device_status for select using (true);

create policy "Public insert — device_status"
  on device_status for insert with check (true);

create index if not exists idx_device_status_created_at
  on device_status (created_at desc);


-- ─── ENABLE REALTIME ──────────────────────────────────────────────────────
-- After running this, ALSO enable Realtime in:
--   Supabase Dashboard → Database → Replication → toggle all three tables.

alter publication supabase_realtime add table gas_levels;
alter publication supabase_realtime add table gas_leakages;
alter publication supabase_realtime add table device_status;


-- ─── ANALYTICS VIEWS ──────────────────────────────────────────────────────

create or replace view weekly_leak_summary as
select
  date_trunc('day', created_at at time zone 'UTC') as day,
  count(*) filter (where severity = 'high')        as high_count,
  count(*) filter (where severity = 'low')         as low_count,
  count(*) filter (where severity != 'safe')       as total_count
from gas_leakages
where created_at >= now() - interval '7 days'
  and is_calibrating = false
group by day
order by day;

create or replace view daily_gas_usage as
select
  date_trunc('day', created_at at time zone 'UTC') as day,
  round(avg(level_percent)::numeric,  1)           as avg_level,
  round(min(level_percent)::numeric,  1)           as min_level,
  round(max(level_percent)::numeric,  1)           as max_level,
  round(avg(temperature_c)::numeric,  1)           as avg_temp_c,
  count(*)                                         as reading_count,
  count(*) filter (where is_valid_reading = false) as error_count
from gas_levels
where created_at >= now() - interval '30 days'
group by day
order by day;

create or replace view latest_sensor_health as
select
  g.level_percent,
  g.filtered_distance_mm,
  g.echo_strength_mv,
  g.temperature_c,
  g.is_valid_reading,
  g.created_at         as last_reading_at,
  d.ip_address,
  d.firmware_ver,
  d.tank_height_mm,
  d.uptime_sec,
  d.created_at         as last_heartbeat_at
from gas_levels g
cross join lateral (
  select * from device_status order by created_at desc limit 1
) d
order by g.created_at desc
limit 1;


-- ─── OPTIONAL: Auto-clean old data ────────────────────────────────────────
-- Uncomment + schedule via Supabase Edge Functions / pg_cron if needed.
-- create or replace function cleanup_old_readings()
-- returns void language plpgsql as $$
-- begin
--   delete from gas_levels    where created_at < now() - interval '30 days';
--   delete from gas_leakages  where created_at < now() - interval '90 days';
--   delete from device_status where created_at < now() - interval '7 days';
-- end;
-- $$;
