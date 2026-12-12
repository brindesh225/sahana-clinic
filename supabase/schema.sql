-- Sahana Clinic: run this entire file in Supabase SQL Editor.
create extension if not exists pgcrypto;
create table if not exists public.doctor_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'Dr. Vijay Prasad N',
  created_at timestamptz not null default now()
);
create table if not exists public.patients (
  id uuid primary key default gen_random_uuid(),
  full_name text not null,
  age int not null check (age between 0 and 120),
  gender text not null check (gender in ('Male','Female','Other')),
  phone text not null unique,
  address text not null,
  email text,
  created_at timestamptz not null default now()
);
create table if not exists public.queue_settings (
  id int primary key default 1 check (id = 1),
  is_paused boolean not null default false,
  average_duration int not null default 10 check (average_duration between 1 and 180),
  updated_at timestamptz not null default now()
);
insert into public.queue_settings(id) values (1) on conflict do nothing;
create table if not exists public.appointments (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.patients(id),
  appointment_date date not null,
  token_number int not null,
  token_label text not null,
  appointment_type text not null default 'normal' check (appointment_type in ('normal','emergency','walkin')),
  status text not null default 'waiting' check (status in ('waiting','called','consulting','completed','cancelled','no_show','emergency_requested')),
  priority int not null default 100,
  duration_minutes int not null default 10 check (duration_minutes between 1 and 180),
  doctor_approved boolean not null default false,
  clinical_note text,
  called_at timestamptz,
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  unique(appointment_date, token_number)
);
create index if not exists appointments_date_status_idx on public.appointments(appointment_date,status,priority,token_number);
create table if not exists public.audit_log (
  id bigint generated always as identity primary key,
  appointment_id uuid references public.appointments(id) on delete set null,
  actor uuid,
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create or replace function public.is_doctor() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.doctor_profiles where user_id=auth.uid());
$$;

-- Public patient registration. Phone is the unique patient identifier.
create or replace function public.register_patient(p_name text,p_age int,p_gender text,p_phone text,p_address text,p_email text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p public.patients;
begin
 if length(regexp_replace(coalesce(p_phone,''),'[^0-9]','','g')) < 10 then raise exception 'Enter a valid mobile number'; end if;
 insert into public.patients(full_name,age,gender,phone,address,email)
 values(trim(p_name),p_age,p_gender,regexp_replace(p_phone,'[^0-9]','','g'),trim(p_address),nullif(trim(p_email),''))
 on conflict(phone) do nothing
 returning * into p;
 if p.id is null then select * into p from public.patients where phone=regexp_replace(p_phone,'[^0-9]','','g'); end if;
 return jsonb_build_object('registered',true);
end; $$;

-- Atomic token allocation prevents duplicate tokens during concurrent bookings.
create or replace function public.book_appointment(p_phone text,p_date date,p_type text default 'normal')
returns jsonb language plpgsql security definer set search_path=public as $$
declare p public.patients; n int; a public.appointments; label text;
begin
 select * into p from public.patients where phone=regexp_replace(p_phone,'[^0-9]','','g');
 if p.id is null then raise exception 'Patient not registered. Register first.'; end if;
 if p_date < current_date or p_date > current_date + 60 then raise exception 'Choose a date within the next 60 days'; end if;
 if p_type not in ('normal','emergency') then raise exception 'Invalid appointment type'; end if;
 perform pg_advisory_xact_lock(hashtext(p_date::text));
 select coalesce(max(token_number),0)+1 into n from public.appointments where appointment_date=p_date;
 label := 'S' || lpad(n::text,3,'0');
 insert into public.appointments(patient_id,appointment_date,token_number,token_label,appointment_type,status,priority,doctor_approved)
 values(p.id,p_date,n,label,p_type,case when p_type='emergency' then 'emergency_requested' else 'waiting' end,100,false) returning * into a;
 return jsonb_build_object('id',a.id,'token',a.token_label,'date',a.appointment_date,'status',a.status);
end; $$;

-- Patient lookup returns only the matching token + phone record.
create or replace function public.track_appointment(p_token text,p_phone text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.appointments; p public.patients; ahead int; serving text; wait_mins int;
begin
 select * into a from public.appointments where token_label=upper(trim(p_token)) and appointment_date >= current_date-1;
 if a.id is null then raise exception 'Appointment not found'; end if;
 select * into p from public.patients where id=a.patient_id and phone=regexp_replace(p_phone,'[^0-9]','','g');
 if p.id is null then raise exception 'Token or mobile number is incorrect'; end if;
 select count(*) into ahead from public.appointments x where x.appointment_date=a.appointment_date and x.status in ('waiting','called','consulting') and (x.priority,x.token_number)<(a.priority,a.token_number) and a.status not in ('completed','cancelled','no_show');
 select token_label into serving from public.appointments where appointment_date=a.appointment_date and status in ('called','consulting') order by priority,token_number limit 1;
 select coalesce(sum(duration_minutes),0)::int into wait_mins from public.appointments x where x.appointment_date=a.appointment_date and x.status in ('called','consulting','waiting') and (x.priority,x.token_number)<=(a.priority,a.token_number) and x.id<>a.id;
 return jsonb_build_object('token',a.token_label,'date',a.appointment_date,'status',a.status,'ahead',case when a.status in ('completed','cancelled','no_show') then 0 else ahead end,'serving',serving,'wait_minutes',case when a.status in ('completed','cancelled','no_show') then 0 else wait_mins end,'patient_name',p.full_name);
end; $$;

create or replace function public.cancel_appointment(p_token text,p_phone text)
returns boolean language plpgsql security definer set search_path=public as $$
declare a public.appointments; p public.patients;
begin
 select * into a from public.appointments where token_label=upper(trim(p_token)) and appointment_date>=current_date;
 if a.id is null then raise exception 'Appointment not found'; end if;
 select * into p from public.patients where id=a.patient_id and phone=regexp_replace(p_phone,'[^0-9]','','g');
 if p.id is null then raise exception 'Token or mobile number is incorrect'; end if;
 if a.status not in ('waiting','emergency_requested') then raise exception 'This appointment can no longer be cancelled online'; end if;
 update public.appointments set status='cancelled' where id=a.id;
 return true;
end; $$;

create or replace function public.doctor_queue(p_date date default current_date)
returns jsonb language plpgsql security definer set search_path=public as $$
declare result jsonb; settings public.queue_settings;
begin
 if not public.is_doctor() then raise exception 'Not authorized'; end if;
 select * into settings from public.queue_settings where id=1;
 select jsonb_build_object('paused',settings.is_paused,'appointments',coalesce(jsonb_agg(jsonb_build_object('id',a.id,'token',a.token_label,'name',p.full_name,'phone',p.phone,'age',p.age,'gender',p.gender,'type',a.appointment_type,'status',a.status,'priority',a.priority,'duration',a.duration_minutes,'approved',a.doctor_approved,'note',a.clinical_note,'created_at',a.created_at) order by a.priority,a.token_number),'[]'::jsonb)) into result
 from public.appointments a join public.patients p on p.id=a.patient_id where a.appointment_date=p_date;
 return result;
end; $$;

create or replace function public.doctor_action(p_appointment uuid,p_action text,p_value int default null,p_note text default null)
returns boolean language plpgsql security definer set search_path=public as $$
declare a public.appointments;
begin
 if not public.is_doctor() then raise exception 'Not authorized'; end if;
 select * into a from public.appointments where id=p_appointment for update;
 if a.id is null then raise exception 'Appointment not found'; end if;
 if p_action='call' then
   if (select is_paused from public.queue_settings where id=1) then raise exception 'Queue is paused'; end if;
   if exists(select 1 from public.appointments where appointment_date=a.appointment_date and status in ('called','consulting')) then raise exception 'A patient is already called or consulting'; end if;
   update public.appointments set status='called',called_at=now() where id=a.id and status='waiting';
 elsif p_action='complete' then
   update public.appointments set status='completed',completed_at=now() where id=a.id and status in ('called','consulting');
   update public.appointments set status='called',called_at=now() where id=(select id from public.appointments where appointment_date=a.appointment_date and status='waiting' order by priority,token_number limit 1) and not exists(select 1 from public.appointments where appointment_date=a.appointment_date and status in ('called','consulting')) and not (select is_paused from public.queue_settings where id=1);
 elsif p_action='start' then update public.appointments set status='consulting',started_at=now() where id=a.id and status='called';
 elsif p_action='no_show' then
   if a.called_at is null or a.called_at > now() - interval '5 minutes' then raise exception 'Five-minute grace period has not elapsed'; end if;
   update public.appointments set status='no_show' where id=a.id and status='called';
   update public.appointments set status='called',called_at=now() where id=(select id from public.appointments where appointment_date=a.appointment_date and status='waiting' order by priority,token_number limit 1) and not exists(select 1 from public.appointments where appointment_date=a.appointment_date and status in ('called','consulting')) and not (select is_paused from public.queue_settings where id=1);
 elsif p_action='late' then update public.appointments set status='waiting',priority=100 where id=a.id and status='no_show';
 elsif p_action='accept_emergency' then update public.appointments set status='waiting',doctor_approved=true,priority=1 where id=a.id and status='emergency_requested';
 elsif p_action='duration' then update public.appointments set duration_minutes=greatest(1,least(180,coalesce(p_value,10))) where id=a.id;
 elsif p_action='priority' then update public.appointments set priority=greatest(1,least(999,coalesce(p_value,50))) where id=a.id;
 elsif p_action='note' then update public.appointments set clinical_note=p_note where id=a.id;
 else raise exception 'Unknown action'; end if;
 insert into public.audit_log(appointment_id,actor,action,details) values(a.id,auth.uid(),p_action,jsonb_build_object('value',p_value,'note',p_note));
 return true;
end; $$;

create or replace function public.doctor_add_walkin(p_name text,p_age int,p_gender text,p_phone text,p_address text,p_duration int default 10,p_priority int default 50)
returns jsonb language plpgsql security definer set search_path=public as $$
declare p public.patients; a public.appointments; n int;
begin
 if not public.is_doctor() then raise exception 'Not authorized'; end if;
 insert into public.patients(full_name,age,gender,phone,address) values(trim(p_name),p_age,p_gender,regexp_replace(p_phone,'[^0-9]','','g'),coalesce(nullif(trim(p_address),''),'Added by doctor'))
 on conflict(phone) do update set full_name=excluded.full_name,age=excluded.age,gender=excluded.gender,address=excluded.address returning * into p;
 perform pg_advisory_xact_lock(hashtext(current_date::text));
 select coalesce(max(token_number),0)+1 into n from public.appointments where appointment_date=current_date;
 insert into public.appointments(patient_id,appointment_date,token_number,token_label,appointment_type,status,priority,duration_minutes,doctor_approved)
 values(p.id,current_date,n,'S'||lpad(n::text,3,'0'),'walkin','waiting',greatest(1,least(999,p_priority)),greatest(1,least(180,p_duration)),true) returning * into a;
 insert into public.audit_log(appointment_id,actor,action,details) values(a.id,auth.uid(),'walkin_added',jsonb_build_object('priority',p_priority));
 return jsonb_build_object('token',a.token_label);
end; $$;
create or replace function public.set_queue_paused(p_paused boolean) returns boolean language plpgsql security definer set search_path=public as $$
begin if not public.is_doctor() then raise exception 'Not authorized'; end if; update public.queue_settings set is_paused=p_paused,updated_at=now() where id=1; return true; end; $$;

alter table public.doctor_profiles enable row level security;
alter table public.patients enable row level security;
alter table public.appointments enable row level security;
alter table public.queue_settings enable row level security;
alter table public.audit_log enable row level security;
create policy "doctor reads profiles" on public.doctor_profiles for select to authenticated using (public.is_doctor());
create policy "doctor manages patients" on public.patients for all to authenticated using (public.is_doctor()) with check (public.is_doctor());
create policy "doctor manages appointments" on public.appointments for all to authenticated using (public.is_doctor()) with check (public.is_doctor());
create policy "doctor reads settings" on public.queue_settings for select to authenticated using (public.is_doctor());
create policy "doctor updates settings" on public.queue_settings for update to authenticated using (public.is_doctor()) with check (public.is_doctor());
create policy "doctor reads audit" on public.audit_log for select to authenticated using (public.is_doctor());
grant execute on function public.register_patient(text,int,text,text,text,text) to anon,authenticated;
grant execute on function public.book_appointment(text,date,text) to anon,authenticated;
grant execute on function public.track_appointment(text,text) to anon,authenticated;
grant execute on function public.cancel_appointment(text,text) to anon,authenticated;
grant execute on function public.doctor_queue(date) to authenticated;
grant execute on function public.doctor_action(uuid,text,int,text) to authenticated;
grant execute on function public.doctor_add_walkin(text,int,text,text,text,int,int) to authenticated;
grant execute on function public.set_queue_paused(boolean) to authenticated;
-- Create doctor user in Supabase Auth, then insert their auth.users UUID below:
-- insert into public.doctor_profiles(user_id,display_name) values ('AUTH-USER-UUID','Dr. Vijay Prasad N');

-- Enable realtime updates for the doctor queue.
do $$ begin
 if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='appointments') then alter publication supabase_realtime add table public.appointments; end if;
 if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='queue_settings') then alter publication supabase_realtime add table public.queue_settings; end if;
end $$;
