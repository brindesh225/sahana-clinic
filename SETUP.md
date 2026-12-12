# Sahana Clinic Queue Management System

React + Vite + Tailwind CSS + Supabase starter implementation for one clinic.

## 1. Requirements
- Node.js 20.19+ (or a supported current LTS release)
- A Supabase project

## 2. Configure Supabase
1. Create a project at https://supabase.com.
2. Open **SQL Editor** and run the complete `supabase/schema.sql` file.
3. In **Authentication → Users**, create the doctor's account using the clinic's authorized email and a strong password. Do not enable public doctor sign-up.
4. Copy the new user's UUID from Authentication → Users.
5. In SQL Editor, run (replace the UUID):

   ```sql
   insert into public.doctor_profiles(user_id, display_name)
   values ('YOUR-AUTH-USER-UUID', 'Dr. Vijay Prasad N');
   ```

6. In Project Settings → API, copy the Project URL and the publishable/anon key. Never put the `service_role` key in a browser app.

## 3. Run locally
1. Copy `.env.example` to `.env`.
2. Fill in `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY`.
3. Run:

   ```bash
   npm install
   npm run dev
   ```
4. Open the local URL printed by Vite.
5. Test a patient registration, normal booking, emergency request, patient tracking, cancellation, and doctor login.

## 4. Deploy
- Build with `npm run build`; output is in `dist/`.
- Deploy the repository to Render as a **Static Site** (or another static host).
- Build command: `npm install && npm run build`
- Publish directory: `dist`
- Add `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` as build environment variables.

## 5. Implemented in this starter
- Single clinic identity and contact details.
- Patient registration with mobile number as unique identifier.
- Normal and emergency appointment requests with atomic daily token generation.
- Patient tracking and cancellation verified by token + mobile number.
- Doctor email/password login using Supabase Auth and doctor allow-list table.
- Doctor queue, emergency approval, priority/duration adjustment, walk-in creation, pause/resume, call/start/complete/no-show and late-arrival override.
- Realtime refresh for appointments, plus 15-second fallback refresh.
- English, Kannada and Hindi UI dictionaries.
- Five-minute grace enforced by the database before a called patient can be marked no-show.
- On completion or valid no-show, the next eligible waiting patient is automatically called.

## 6. Important production checklist
- The public patient workflow currently uses phone number as the patient identifier. For stronger identity assurance, add SMS OTP verification before registration, booking and cancellation; do not treat caller ID or an entered number as proof of identity.
- Add a scheduled backend job to flag called appointments after the five-minute grace period if the clinic wants unattended automatic no-show processing. This starter requires the doctor to press No-show after the grace period.
- Configure Supabase Auth rate limits, backups, monitoring and database point-in-time recovery as appropriate.
- Review applicable Indian privacy and healthcare requirements before storing real patient data. Use HTTPS, restrict project access, and never expose service-role credentials.
- Confirm clinic-specific hours, holidays, address pin, and consultation policies with the clinic before public launch.
- The emergency request feature is not an emergency medical service. Display clear instructions to seek immediate emergency care when needed.
