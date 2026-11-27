import React, { useEffect, useMemo, useState } from 'react'
import { Search, RefreshCw, Users, Lock, CheckCircle2, Clock3 } from 'lucide-react'
import { supabase } from '@/lib/supabase'
import { useAuth } from '@/hooks/useAuth'
import { useToast } from '@/hooks/useToast'
import { Input } from '@/components/ui/input'
import { Button } from '@/components/ui/button'
import { DataTable } from '@/components/ui/data-table'
import { type ColumnDef } from '@tanstack/react-table'
import { formatDate } from '@/lib/utils'

type CandidateRow = { id:string; candidate_name:string; mobile_number:string; email_address:string; current_location:string|null; total_experience:number|null; skills:string[]|null; created_at:string }
type Engagement = { candidate_id:string; status:string; requirement_id:string; requirements?:{requirement_title:string;fg_id:string}|null }
const LOCKED = ['shortlisted','interview_scheduled','l1_cleared','l2_cleared','final_round','offered','joined']

export function CandidateBankPage() {
  const { isAdmin, isLeadership } = useAuth()
  const { toast } = useToast()
  const [rows,setRows] = useState<CandidateRow[]>([])
  const [engagements,setEngagements] = useState<Engagement[]>([])
  const [query,setQuery] = useState('')
  const [loading,setLoading] = useState(true)
  const [refreshing,setRefreshing] = useState(false)

  const load = async (quiet=false) => {
    if (quiet) setRefreshing(true); else setLoading(true)
    const [c,e] = await Promise.all([
      supabase.from('candidates').select('id,candidate_name,mobile_number,email_address,current_location,total_experience,skills,created_at').order('created_at',{ascending:false}).limit(1000),
      supabase.from('submissions').select('candidate_id,status,requirement_id,requirements(requirement_title,fg_id)').in('status',LOCKED),
    ])
    if (c.error || e.error) toast({title:'Could not load candidate bank',description:c.error?.message || e.error?.message,variant:'destructive'})
    setRows((c.data ?? []) as CandidateRow[]); setEngagements((e.data ?? []) as unknown as Engagement[])
    setLoading(false); setRefreshing(false)
  }
  useEffect(()=>{ void load() },[])
  const activeByCandidate = useMemo(()=>new Map(engagements.map(x=>[x.candidate_id,x])),[engagements])
  const filtered = useMemo(()=>rows.filter(x=>[x.candidate_name,x.mobile_number,x.email_address,x.current_location,...(x.skills??[])].join(' ').toLowerCase().includes(query.toLowerCase())),[rows,query])
  const columns:ColumnDef<CandidateRow>[] = [
    {accessorKey:'candidate_name',header:'Candidate',cell:({row})=><div className="font-medium">{row.original.candidate_name}</div>},
    {accessorKey:'mobile_number',header:'Mobile'},
    {accessorKey:'email_address',header:'Email'},
    {accessorKey:'current_location',header:'Location',cell:({row})=>row.original.current_location||'—'},
    {accessorKey:'total_experience',header:'Experience',cell:({row})=>row.original.total_experience==null?'—':`${row.original.total_experience} yrs`},
    {id:'availability',header:'Availability',cell:({row})=>{const a=activeByCandidate.get(row.original.id);return a?<span className="inline-flex items-center gap-1 rounded-full bg-amber-500/10 px-2 py-1 text-xs text-amber-600"><Lock className="h-3 w-3"/> Engaged</span>:<span className="inline-flex items-center gap-1 rounded-full bg-emerald-500/10 px-2 py-1 text-xs text-emerald-600"><CheckCircle2 className="h-3 w-3"/> Available</span>}},
    {id:'engagement',header:'Active requirement',cell:({row})=>{const a=activeByCandidate.get(row.original.id);return a?.requirements?.requirement_title || '—'}},
    {accessorKey:'created_at',header:'Added',cell:({row})=>formatDate(row.original.created_at)},
  ]
  return <div className="space-y-4">
    <div className="page-header"><div><h1 className="page-title">Central Candidate Bank</h1><p className="text-sm text-muted-foreground">One searchable talent pool with live engagement availability.</p></div><Button variant="outline" size="sm" onClick={()=>void load(true)} disabled={refreshing}><RefreshCw className={`h-3.5 w-3.5 mr-1.5 ${refreshing?'animate-spin':''}`}/>Refresh</Button></div>
    <div className="grid gap-3 sm:grid-cols-3">
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><Users className="h-4 w-4"/> Total candidates</div><div className="mt-2 text-2xl font-semibold">{loading?'—':rows.length}</div></div>
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><CheckCircle2 className="h-4 w-4"/> Available</div><div className="mt-2 text-2xl font-semibold">{loading?'—':rows.length-activeByCandidate.size}</div></div>
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><Clock3 className="h-4 w-4"/> In active process</div><div className="mt-2 text-2xl font-semibold">{loading?'—':activeByCandidate.size}</div></div>
    </div>
    <div className="flex items-center gap-2 max-w-xl"><div className="relative flex-1"><Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-muted-foreground"/><Input className="pl-9" placeholder="Search name, mobile, email, skills or location…" value={query} onChange={e=>setQuery(e.target.value)}/></div></div>
    <DataTable data={filtered} columns={columns} searchPlaceholder="Filter candidates…" />
    <p className="text-xs text-muted-foreground">{isAdmin?'Admin view':isLeadership?'Leadership view':'Recruiter view'} · Candidate contact details follow existing Supabase access policies. Active engagement locks are enforced by the database migration.</p>
  </div>
}
