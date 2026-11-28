import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.0'

const corsHeaders = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type' }

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  try {
    const authHeader = req.headers.get('Authorization')
    if (!authHeader) return new Response(JSON.stringify({ error: 'Missing authorization header' }), { status: 401, headers: corsHeaders })
    const url = Deno.env.get('SUPABASE_URL')!
    const anon = Deno.env.get('SUPABASE_ANON_KEY')!
    const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
    const callerClient = createClient(url, anon, { global: { headers: { Authorization: authHeader } } })
    const { data: { user }, error: authError } = await callerClient.auth.getUser()
    if (authError || !user) return new Response(JSON.stringify({ error: 'Invalid session' }), { status: 401, headers: corsHeaders })
    const { data: actor } = await callerClient.from('profiles').select('role,status').eq('id', user.id).single()
    if (actor?.role !== 'admin' || actor?.status !== 'approved') return new Response(JSON.stringify({ error: 'Forbidden: approved Admin only' }), { status: 403, headers: corsHeaders })

    const body = await req.json()
    const email = String(body.email ?? '').trim().toLowerCase()
    const fullName = String(body.full_name ?? '').trim()
    const role = String(body.role ?? 'recruiter')
    if (!email || !fullName || !['admin','leadership','recruiter'].includes(role)) return new Response(JSON.stringify({ error: 'Valid email, full name and role are required' }), { status: 400, headers: corsHeaders })

    const admin = createClient(url, service)
    const { data: invited, error: inviteError } = await admin.auth.admin.inviteUserByEmail(email, { data: { full_name: fullName }, redirectTo: `${Deno.env.get('SITE_URL') ?? ''}/reset-password` })
    if (inviteError || !invited.user) return new Response(JSON.stringify({ error: inviteError?.message ?? 'Could not invite user' }), { status: 400, headers: corsHeaders })

    // handle_new_user creates a least-privilege pending profile. Apply the
    // approved role and employee metadata only after invitation succeeds.
    const profilePayload: Record<string, unknown> = {
      full_name: fullName, role, status: 'approved', phone: body.phone || null,
      designation: body.designation || null, department: body.department || null,
      band: body.band || null, date_of_joining: body.date_of_joining || null,
      employee_id: body.employee_id || null, employee_id_source: body.employee_id ? 'manual' : 'auto',
      account_created_by: user.id, invitation_status: 'invited',
    }
    const { error: profileError } = await admin.from('profiles').update(profilePayload).eq('id', invited.user.id)
    if (profileError) {
      await admin.auth.admin.deleteUser(invited.user.id)
      return new Response(JSON.stringify({ error: `Account invitation rolled back: ${profileError.message}` }), { status: 500, headers: corsHeaders })
    }
    return new Response(JSON.stringify({ success: true, user_id: invited.user.id, email, role }), { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } })
  } catch (error) {
    return new Response(JSON.stringify({ error: error instanceof Error ? error.message : 'Unexpected error' }), { status: 500, headers: corsHeaders })
  }
})
