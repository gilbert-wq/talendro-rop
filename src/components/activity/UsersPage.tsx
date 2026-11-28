import React, { useEffect, useState } from 'react'
import { type ColumnDef } from '@tanstack/react-table'
import { CheckCircle, XCircle, UserX, UserCheck, RotateCcw, Shield, Briefcase, Plus } from 'lucide-react'
import { supabase } from '@/lib/supabase'
import { useToast } from '@/hooks/useToast'
import { logActivity } from '@/lib/activityLogger'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/components'
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogFooter } from '@/components/ui/forms'
import { DataTable } from '@/components/ui/data-table'
import { RecruiterProfileCard } from '@/components/users/RecruiterProfileCard'
import { formatDateTime, getStatusBadgeClass, cn } from '@/lib/utils'

interface Profile {
  id: string
  email: string
  full_name: string
  role: string
  status: string
  phone: string | null
  employee_id?: string | null
  band?: string | null
  is_primary_admin?: boolean
  created_at: string
}

const ROLE_OPTIONS = [
  { value: 'recruiter', label: 'Recruiter' },
  { value: 'leadership', label: 'Leadership' },
  { value: 'admin', label: 'Admin' },
]

export function UsersPage() {
  const { toast } = useToast()
  const [users, setUsers] = useState<Profile[]>([])
  const [, setLoading] = useState(true)
  const [profileCardUserId, setProfileCardUserId] = useState<string | null>(null)
  const [createOpen, setCreateOpen] = useState(false)
  const [creating, setCreating] = useState(false)
  const [newUser, setNewUser] = useState({ full_name: '', email: '', role: 'recruiter', band: '', designation: '', department: '', phone: '', date_of_joining: '', employee_id: '' })

  useEffect(() => { fetchUsers() }, [])

  const fetchUsers = async () => {
    setLoading(true)
    const { data } = await supabase.from('profiles').select('*').order('created_at', { ascending: false })
    setUsers(data ?? [])
    setLoading(false)
  }

  const updateStatus = async (user: Profile, status: string) => {
    if (user.is_primary_admin) { toast({ title: 'Protected primary Admin', description: 'This account cannot be deactivated or removed.', variant: 'destructive' }); return }
    const { error } = await supabase.from('profiles').update({ status }).eq('id', user.id)
    if (error) { toast({ title: 'Could not update user status', description: error.message, variant: 'destructive' }); return }
    await logActivity({
      module: 'Users', action: `${status} recruiter`, details: user.full_name, recordId: user.id,
      activityType: status === 'approved' ? 'user_approved' : status === 'rejected' ? 'user_rejected' : undefined,
    })
    toast({ title: `User ${status}`, variant: 'success' })
    fetchUsers()
  }

  // "based on the role their UI will change automatically" — this is the
  // one control point for that: an admin moves a person between
  // recruiter/leadership/admin here, and every RLS policy + frontend
  // gate (Sidebar, RequireLeadership, Requirements columns, Clients
  // access) reads from this same profiles.role value.
  const updateRole = async (user: Profile, role: string) => {
    if (user.is_primary_admin) { toast({ title: 'Protected primary Admin', description: 'The primary Admin role cannot be changed.', variant: 'destructive' }); return }
    if (role === user.role) return
    if (!window.confirm(`Change ${user.full_name}'s role from ${user.role.replace('_', ' ')} to ${role.replace('_', ' ')}?`)) return
    const { error } = await supabase.from('profiles').update({ role }).eq('id', user.id)
    if (error) {
      toast({ title: 'Could not update role', description: error.message, variant: 'destructive' })
      return
    }
    await logActivity({ module: 'Users', action: 'Changed role', details: `${user.full_name}: ${user.role} → ${role}`, recordId: user.id, activityType: 'role_changed' })
    toast({ title: 'Role updated', variant: 'success' })
    fetchUsers()
  }

  const [resettingId, setResettingId] = useState<string | null>(null)

  const resetPassword = async (user: Profile) => {
    if (!window.confirm(`Reset ${user.full_name}'s password? Their current password will stop working immediately and they'll get an email to set a new one.`)) return
    setResettingId(user.id)
    try {
      // Server-side function using the service-role key — see
      // supabase/functions/admin-reset-password/index.ts. This is the
      // genuine admin-triggered reset (works for ANY account: recruiter,
      // leadership, or admin), unlike resetPasswordForEmail which only
      // supports a user requesting their own reset.
      const { data: sessionData } = await supabase.auth.getSession()
      const token = sessionData.session?.access_token
      const { data, error } = await supabase.functions.invoke('admin-reset-password', {
        body: { targetUserId: user.id },
        headers: token ? { Authorization: `Bearer ${token}` } : undefined,
      })
      if (error || (data as any)?.error) {
        throw new Error((data as any)?.error ?? error?.message ?? 'Unknown error')
      }
      await logActivity({ module: 'Users', action: 'Reset password', details: user.full_name, recordId: user.id, activityType: 'password_reset' })
      toast({ title: 'Password reset', description: `${user.full_name} will receive an email to set a new password.`, variant: 'success' })
    } catch (err: any) {
      toast({ title: 'Could not reset password', description: err?.message, variant: 'destructive' })
    } finally {
      setResettingId(null)
    }
  }

  const createUser = async () => {
    if (!newUser.full_name.trim() || !newUser.email.trim()) { toast({ title: 'Name and official email are required', variant: 'destructive' }); return }
    setCreating(true)
    try {
      const { data: sessionData } = await supabase.auth.getSession()
      const token = sessionData.session?.access_token
      const { data, error } = await supabase.functions.invoke('admin-create-user', { body: newUser, headers: token ? { Authorization: `Bearer ${token}` } : undefined })
      if (error || (data as any)?.error) throw new Error((data as any)?.error ?? error?.message ?? 'Could not create account')
      await logActivity({ module: 'Users', action: 'Created employee account', details: `${newUser.full_name} · ${newUser.role}` })
      toast({ title: 'Account invitation sent', description: `Activation email sent to ${newUser.email}.`, variant: 'success' })
      setCreateOpen(false); setNewUser({ full_name: '', email: '', role: 'recruiter', band: '', designation: '', department: '', phone: '', date_of_joining: '', employee_id: '' }); fetchUsers()
    } catch (err: any) { toast({ title: 'Could not create account', description: err?.message, variant: 'destructive' }) }
    finally { setCreating(false) }
  }

  const updateEmployeeField = async (u: Profile, field: 'employee_id' | 'band') => {
    const current = (u as any)[field] ?? ''
    const value = window.prompt(field === 'employee_id' ? 'Enter existing employee ID' : 'Enter employee band', current)
    if (value === null || value.trim() === current) return
    const updatePayload = field === 'employee_id' ? { employee_id: value.trim() || null, employee_id_source: value.trim() ? 'manual' : 'auto' } : { band: value.trim() || null }
    const { error } = await supabase.from('profiles').update(updatePayload as any).eq('id', u.id)
    if (error) { toast({ title: `Could not update ${field}`, description: error.message, variant: 'destructive' }); return }
    await logActivity({ module: 'Users', action: `Updated ${field}`, details: `${u.full_name}: ${current || 'blank'} → ${value.trim() || 'blank'}`, recordId: u.id })
    toast({ title: `${field === 'employee_id' ? 'Employee ID' : 'Band'} updated`, variant: 'success' }); fetchUsers()
  }

  const pending = users.filter(u => u.status === 'pending')

  const columns: ColumnDef<Profile>[] = [
    {
      accessorKey: 'full_name', header: 'Name',
      cell: ({ row }) => (
        <button
          type="button"
          onClick={() => setProfileCardUserId(row.original.id)}
          className="flex items-center gap-2 hover:underline text-left"
        >
          <div className="h-7 w-7 rounded-full bg-primary/10 flex items-center justify-center text-primary text-xs font-bold">
            {row.original.full_name?.charAt(0)?.toUpperCase()}
          </div>
          <span className="font-medium">{row.original.full_name}</span>
        </button>
      ),
    },
    { accessorKey: 'email', header: 'Email', cell: ({ row }) => <span className="text-xs">{row.original.email}</span> },
    { id: 'employee_id', header: 'Employee ID', cell: ({ row }) => <button className="text-xs font-mono text-primary hover:underline" onClick={() => updateEmployeeField(row.original, 'employee_id')}>{row.original.employee_id || 'Add ID'}</button> },
    { id: 'band', header: 'Band', cell: ({ row }) => <button className="text-xs text-primary hover:underline" onClick={() => updateEmployeeField(row.original, 'band')}>{row.original.band || 'Set band'}</button> },
    {
      accessorKey: 'role', header: 'Role',
      cell: ({ row }) => {
        const u = row.original
        return (
          <div className="flex items-center gap-1.5">
            {u.role === 'admin' && <Shield className="h-3 w-3 text-primary flex-shrink-0" />}
            {u.role === 'leadership' && <Briefcase className="h-3 w-3 text-primary flex-shrink-0" />}
            <select
              value={u.role}
              disabled={Boolean(u.is_primary_admin)}
              onChange={e => updateRole(u, e.target.value)}
              className="text-sm capitalize bg-transparent border rounded-md px-1.5 py-0.5 hover:border-primary focus:outline-none focus:ring-1 focus:ring-primary"
            >
              {ROLE_OPTIONS.map(opt => <option key={opt.value} value={opt.value}>{opt.label}</option>)}
            </select>
          </div>
        )
      },
    },
    {
      accessorKey: 'status', header: 'Status',
      cell: ({ row }) => (
        <span className={cn("inline-flex items-center rounded-full px-2 py-0.5 text-xs font-semibold", getStatusBadgeClass(row.original.status))}>
          {row.original.status}
        </span>
      ),
    },
    { accessorKey: 'created_at', header: 'Registered', cell: ({ row }) => formatDateTime(row.original.created_at) },
    {
      id: 'actions', header: 'Actions',
      cell: ({ row }) => {
        const u = row.original
        return (
          <div className="flex items-center gap-1">
            {!u.is_primary_admin && u.status === 'pending' && (
              <>
                <Button variant="ghost" size="icon" className="h-7 w-7 text-emerald-600" title="Approve" aria-label="Approve" onClick={() => updateStatus(u, 'approved')}>
                  <CheckCircle className="h-3.5 w-3.5" />
                </Button>
                <Button variant="ghost" size="icon" className="h-7 w-7 text-destructive" title="Reject" aria-label="Reject" onClick={() => updateStatus(u, 'rejected')}>
                  <XCircle className="h-3.5 w-3.5" />
                </Button>
              </>
            )}
            {!u.is_primary_admin && u.status === 'approved' && (
              <Button variant="ghost" size="icon" className="h-7 w-7 text-amber-600" title="Deactivate" aria-label="Deactivate" onClick={() => updateStatus(u, 'inactive')}>
                <UserX className="h-3.5 w-3.5" />
              </Button>
            )}
            {!u.is_primary_admin && (u.status === 'inactive' || u.status === 'rejected') && (
              <Button variant="ghost" size="icon" className="h-7 w-7 text-emerald-600" title="Activate" aria-label="Activate" onClick={() => updateStatus(u, 'approved')}>
                <UserCheck className="h-3.5 w-3.5" />
              </Button>
            )}
            {!u.is_primary_admin && <Button
              variant="ghost" size="icon" className="h-7 w-7 text-blue-600" title="Reset Password" aria-label="Reset Password"
              onClick={() => resetPassword(u)} disabled={resettingId === u.id}
            >
              <RotateCcw className={cn("h-3.5 w-3.5", resettingId === u.id && "animate-spin")} />
            </Button>}
          </div>
        )
      },
    },
  ]

  return (
    <div className="space-y-4">
      {pending.length > 0 && (
        <div className="rounded-xl border border-amber-200 bg-amber-50 dark:bg-amber-950/30 dark:border-amber-800 p-4">
          <p className="text-sm font-semibold text-amber-800 dark:text-amber-300 mb-2">
            ⚠️ {pending.length} pending approval{pending.length > 1 ? 's' : ''}
          </p>
          <div className="flex flex-wrap gap-2">
            {pending.map(u => (
              <div key={u.id} className="flex items-center gap-2 bg-white dark:bg-amber-900/30 rounded-lg px-3 py-1.5 text-sm border border-amber-200 dark:border-amber-700">
                <span className="font-medium">{u.full_name}</span>
                <span className="text-muted-foreground text-xs">{u.email}</span>
                <Button size="sm" className="h-6 px-2 text-xs bg-emerald-600 hover:bg-emerald-700" onClick={() => updateStatus(u, 'approved')}>Approve</Button>
                <Button size="sm" variant="destructive" className="h-6 px-2 text-xs" onClick={() => updateStatus(u, 'rejected')}>Reject</Button>
              </div>
            ))}
          </div>
        </div>
      )}

      <div className="page-header">
        <div>
          <h1 className="page-title">User Management</h1>
          <p className="text-sm text-muted-foreground">{users.length} users registered</p>
        </div>
        <Button size="sm" onClick={() => setCreateOpen(true)}><Plus className="h-3.5 w-3.5 mr-1.5"/>Create account</Button>
      </div>

      <DataTable data={users} columns={columns} searchPlaceholder="Search users…" />

      <Dialog open={createOpen} onOpenChange={setCreateOpen}>
        <DialogContent className="max-w-xl"><DialogHeader><DialogTitle>Create employee account</DialogTitle></DialogHeader>
          <p className="text-xs text-muted-foreground">An invitation email will be sent so the employee can set their own password. New Recruiter IDs are generated automatically unless an existing ID is entered.</p>
          <div className="grid grid-cols-2 gap-3">
            <div className="space-y-1"><Label>Full name</Label><Input value={newUser.full_name} onChange={e=>setNewUser(f=>({...f,full_name:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Official email</Label><Input type="email" value={newUser.email} onChange={e=>setNewUser(f=>({...f,email:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Role</Label><select className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={newUser.role} onChange={e=>setNewUser(f=>({...f,role:e.target.value}))}>{ROLE_OPTIONS.map(r=><option key={r.value} value={r.value}>{r.label}</option>)}</select></div>
            <div className="space-y-1"><Label>Band</Label><Input value={newUser.band} onChange={e=>setNewUser(f=>({...f,band:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Designation</Label><Input value={newUser.designation} onChange={e=>setNewUser(f=>({...f,designation:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Department</Label><Input value={newUser.department} onChange={e=>setNewUser(f=>({...f,department:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Phone</Label><Input value={newUser.phone} onChange={e=>setNewUser(f=>({...f,phone:e.target.value}))}/></div>
            <div className="space-y-1"><Label>Date of joining</Label><Input type="date" value={newUser.date_of_joining} onChange={e=>setNewUser(f=>({...f,date_of_joining:e.target.value}))}/></div>
            <div className="col-span-2 space-y-1"><Label>Existing Employee ID (optional)</Label><Input value={newUser.employee_id} onChange={e=>setNewUser(f=>({...f,employee_id:e.target.value}))} placeholder="Leave blank to auto-generate for new Recruiters"/></div>
          </div>
          <DialogFooter><Button variant="outline" onClick={()=>setCreateOpen(false)}>Cancel</Button><Button onClick={createUser} disabled={creating}>{creating?'Creating…':'Create & send invitation'}</Button></DialogFooter>
        </DialogContent>
      </Dialog>
      <RecruiterProfileCard
        userId={profileCardUserId}
        open={!!profileCardUserId}
        onOpenChange={(open) => { if (!open) setProfileCardUserId(null) }}
      />
    </div>
  )
}
