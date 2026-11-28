import React, { useEffect, useMemo, useState } from 'react'
import { Search, RefreshCw, Users, Lock, CheckCircle2, Clock3, FileText, Download, Eye, X, MapPin, Phone, Mail, Briefcase, GraduationCap, Building2, Plus } from 'lucide-react'
import { supabase } from '@/lib/supabase'
import { useAuth } from '@/hooks/useAuth'
import { useToast } from '@/hooks/useToast'
import { Input } from '@/components/ui/input'
import { Button } from '@/components/ui/button'
import { formatDate, formatCTC } from '@/lib/utils'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/forms'
import { Separator } from '@/components/ui/components'
import { CandidateFormDialog, type Candidate } from '@/components/kanban/CandidateFormDialog'

type CandidateRow = {
  id: string; candidate_name: string; mobile_number: string; email_address: string
  current_location: string | null; total_experience: number | null; skills: string[] | null; created_at: string
}
type CandidateDetails = CandidateRow & {
  pan_number: string | null; date_of_birth: string | null; preferred_location: string | null
  relevant_experience: number | null; current_employer: string | null; current_ctc: number | null
  expected_ctc: number | null; notice_period: number | null; can_join_within: number | null
  highest_qualification: string | null; university: string | null; passing_year: number | null
  resume_url: string | null; notes: string | null; tags: string[] | null
}
type Engagement = {
  id: string; candidate_id: string; status: string; requirement_id: string; submission_date: string; outcome_reason?: string | null
  requirement_title?: string | null
  fg_id?: string | null
  engagement_owner_name?: string | null
  engagement_owner_role?: string | null
  assigned_role?: string | null
  engagement_owner?: string | null
}
type CandidateDocument = { id: string; document_name: string; document_type: string; file_url: string; created_at: string }

export function CandidateBankPage() {
  const { isAdmin, isLeadership } = useAuth()
  const { toast } = useToast()
  const [rows, setRows] = useState<CandidateRow[]>([])
  const [engagements, setEngagements] = useState<Engagement[]>([])
  const [query, setQuery] = useState('')
  const [loading, setLoading] = useState(true)
  const [refreshing, setRefreshing] = useState(false)
  const [selectedId, setSelectedId] = useState<string | null>(null)
  const [details, setDetails] = useState<CandidateDetails | null>(null)
  const [documents, setDocuments] = useState<CandidateDocument[]>([])
  const [detailLoading, setDetailLoading] = useState(false)
  const [previewUrl, setPreviewUrl] = useState<string | null>(null)
  const [previewName, setPreviewName] = useState('')
  const [fileBusy, setFileBusy] = useState<string | null>(null)
  const [addOpen, setAddOpen] = useState(false)

  const load = async (quiet = false) => {
    if (quiet) setRefreshing(true); else setLoading(true)
    const candidateRows: any[] = []; const engagementRows: any[] = []
    let candidateError: any = null; let engagementError: any = null
    for (let offset = 0; ; offset += 1000) {
      const { data, error } = await supabase.from('candidates').select('id,candidate_name,mobile_number,email_address,current_location,total_experience,skills,created_at').order('created_at', { ascending: false }).range(offset, offset + 999)
      if (error) { candidateError = error; break }
      candidateRows.push(...(data ?? [])); if (!data || data.length < 1000) break
    }
    for (let offset = 0; ; offset += 1000) {
      const { data, error } = await (supabase as any).from('candidate_bank_engagements').select('*').order('submission_date', { ascending: false }).range(offset, offset + 999)
      if (error) { engagementError = error; break }
      engagementRows.push(...(data ?? [])); if (!data || data.length < 1000) break
    }
    if (candidateError || engagementError) toast({ title: 'Could not load candidate bank', description: candidateError?.message || engagementError?.message, variant: 'destructive' })
    setRows(candidateRows as CandidateRow[])
    setEngagements(engagementRows as unknown as Engagement[])
    setLoading(false); setRefreshing(false)
  }

  useEffect(() => { void load() }, [])

  const allByCandidate = useMemo(() => {
    const map = new Map<string, Engagement[]>()
    engagements.forEach(item => map.set(item.candidate_id, [...(map.get(item.candidate_id) ?? []), item]))
    return map
  }, [engagements])
  const activeByCandidate = useMemo(() => {
    const map = new Map<string, Engagement[]>()
    engagements.filter(item => item.status !== 'rejected').forEach(item => map.set(item.candidate_id, [...(map.get(item.candidate_id) ?? []), item]))
    return map
  }, [engagements])

  const openCandidate = async (id: string) => {
    setSelectedId(id); setDetails(null); setDocuments([]); setPreviewUrl(null); setDetailLoading(true)
    const [candidateResult, docsResult] = await Promise.all([
      supabase.from('candidates').select('*').eq('id', id).single(),
      supabase.from('candidate_documents').select('id,document_name,document_type,file_url,created_at').eq('candidate_id', id).order('created_at', { ascending: false }),
    ])
    if (candidateResult.error) toast({ title: 'Could not load candidate details', description: candidateResult.error.message, variant: 'destructive' })
    else setDetails(candidateResult.data as CandidateDetails)
    if (docsResult.error) toast({ title: 'Could not load candidate documents', description: docsResult.error.message, variant: 'destructive' })
    else setDocuments((docsResult.data ?? []) as CandidateDocument[])
    setDetailLoading(false)
  }

  const getFileUrl = async (bucket: 'resumes' | 'candidate-documents', path: string) => {
    // Older records may contain a full Supabase URL rather than a storage path.
    const normalizedPath = path.includes(`/${bucket}/`) ? path.split(`/${bucket}/`).pop()! : path
    const { data, error } = await supabase.storage.from(bucket).createSignedUrl(normalizedPath, 3600)
    if (error || !data?.signedUrl) throw error ?? new Error('Could not create a secure file link')
    return data.signedUrl
  }

  const viewFile = async (bucket: 'resumes' | 'candidate-documents', path: string, name: string) => {
    setFileBusy(path)
    try {
      const url = await getFileUrl(bucket, path)
      setPreviewUrl(url); setPreviewName(name)
    } catch (error) {
      toast({ title: 'Could not open document', description: error instanceof Error ? error.message : 'Please check storage access.', variant: 'destructive' })
    } finally { setFileBusy(null) }
  }

  const downloadFile = async (bucket: 'resumes' | 'candidate-documents', path: string, name: string) => {
    setFileBusy(path)
    try {
      const url = await getFileUrl(bucket, path)
      const response = await fetch(url)
      if (!response.ok) throw new Error('The file could not be downloaded')
      const blobUrl = URL.createObjectURL(await response.blob())
      const anchor = document.createElement('a')
      anchor.href = blobUrl; anchor.download = name; document.body.appendChild(anchor); anchor.click(); anchor.remove()
      URL.revokeObjectURL(blobUrl)
    } catch (error) {
      toast({ title: 'Could not download document', description: error instanceof Error ? error.message : 'Please check storage access.', variant: 'destructive' })
    } finally { setFileBusy(null) }
  }

  const filtered = useMemo(() => rows.filter(x => [x.candidate_name, x.mobile_number, x.email_address, x.current_location, ...(x.skills ?? [])].join(' ').toLowerCase().includes(query.toLowerCase())), [rows, query])


  const selectedEngagements = selectedId ? allByCandidate.get(selectedId) ?? [] : []
  const selectedActiveEngagements = selectedEngagements.filter(item => item.status !== 'rejected')
  const resumeDocs = documents.filter(d => d.document_type === 'resume')
  const otherDocs = documents.filter(d => d.document_type !== 'resume')

  return <div className="space-y-4">
    <div className="page-header"><div><h1 className="page-title">Central Candidate Bank</h1><p className="text-sm text-muted-foreground">One searchable talent pool with candidate profiles, resumes and live engagement visibility.</p></div><div className="flex gap-2"><Button size="sm" onClick={() => setAddOpen(true)}><Plus className="h-3.5 w-3.5 mr-1.5"/>Add Candidate</Button><Button variant="outline" size="sm" onClick={() => void load(true)} disabled={refreshing}><RefreshCw className={`h-3.5 w-3.5 mr-1.5 ${refreshing ? 'animate-spin' : ''}`}/>Refresh</Button></div></div>
    <div className="grid gap-3 sm:grid-cols-3">
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><Users className="h-4 w-4"/> Total candidates</div><div className="mt-2 text-2xl font-semibold">{loading ? '—' : rows.length}</div></div>
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><CheckCircle2 className="h-4 w-4"/> Available</div><div className="mt-2 text-2xl font-semibold">{loading ? '—' : rows.filter(x => !(activeByCandidate.get(x.id)?.length)).length}</div></div>
      <div className="rounded-xl border bg-card p-4"><div className="flex items-center gap-2 text-muted-foreground text-sm"><Clock3 className="h-4 w-4"/> Engaged candidates</div><div className="mt-2 text-2xl font-semibold">{loading ? '—' : rows.filter(x => (activeByCandidate.get(x.id)?.length ?? 0) > 0).length}</div></div>
    </div>
    <div className="flex items-center gap-2 max-w-xl"><div className="relative flex-1"><Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-muted-foreground"/><Input className="pl-9" placeholder="Search name, mobile, email, skills or location…" value={query} onChange={e => setQuery(e.target.value)}/></div></div>
    {loading ? <div className="rounded-xl border bg-card p-10 text-center text-sm text-muted-foreground">Loading candidate cards…</div> : filtered.length === 0 ? <div className="rounded-xl border bg-card p-10 text-center text-sm text-muted-foreground">No candidates found.</div> : <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">{filtered.map(candidate => {
      const links = activeByCandidate.get(candidate.id) ?? []
      const engaged = links.length > 0
      return <button key={candidate.id} type="button" onClick={() => void openCandidate(candidate.id)} className="rounded-xl border bg-card p-4 text-left hover:border-primary/50 hover:shadow-sm transition-all focus:outline-none focus:ring-2 focus:ring-primary/40">
        <div className="flex items-start justify-between gap-2"><div className="flex items-center gap-3 min-w-0"><div className="h-10 w-10 rounded-full bg-primary/10 text-primary flex items-center justify-center font-bold shrink-0">{candidate.candidate_name.charAt(0).toUpperCase()}</div><div className="min-w-0"><p className="font-semibold truncate">{candidate.candidate_name}</p><p className="text-xs text-muted-foreground truncate">{candidate.mobile_number}</p></div></div><span className={`rounded-full px-2 py-1 text-[10px] font-semibold shrink-0 ${engaged ? 'bg-amber-500/10 text-amber-700' : 'bg-emerald-500/10 text-emerald-700'}`}>{engaged ? 'Engaged' : 'Not Engaged'}</span></div>
        <div className="mt-3 grid grid-cols-2 gap-2 text-xs text-muted-foreground"><span>{candidate.current_location || 'Location not added'}</span><span className="text-right">{candidate.total_experience == null ? 'Experience —' : `${candidate.total_experience} yrs experience`}</span></div>
        <div className="mt-3 flex flex-wrap gap-1">{(candidate.skills ?? []).slice(0,3).map(skill=><span key={skill} className="rounded-full bg-muted px-2 py-1 text-[10px]">{skill}</span>)}{(candidate.skills ?? []).length>3&&<span className="text-[10px] text-muted-foreground self-center">+{(candidate.skills ?? []).length-3}</span>}</div>
        {engaged && <div className="mt-3 border-t pt-3 space-y-1.5">{links.slice(0,2).map(link=><div key={link.id} className="text-xs"><p className="font-medium truncate">{link.requirement_title || 'Requirement'} <span className="font-normal text-muted-foreground">· {link.fg_id || 'No FG ID'}</span></p><p className="text-muted-foreground truncate">{link.engagement_owner_name || 'Assigned user'} · {(link.engagement_owner_role || link.assigned_role || 'recruiter').replace('_',' ')} · {link.status.replace(/_/g,' ')}</p>{link.outcome_reason && <p className="text-[10px] text-amber-700 truncate">Reason: {link.outcome_reason}</p>}</div>)}{links.length>2&&<p className="text-[10px] text-primary">+{links.length-2} more JD assignments</p>}</div>}
        <div className="mt-3 flex items-center justify-between border-t pt-2 text-[10px] text-muted-foreground"><span>{candidate.email_address}</span><span>Added {formatDate(candidate.created_at)}</span></div>
      </button>
    })}</div>}
    <p className="text-xs text-muted-foreground">{isAdmin ? 'Admin view' : isLeadership ? 'Leadership view' : 'Recruiter view'} · Select a candidate name to view their full profile, documents and active requirement mapping.</p>

    <Dialog open={!!selectedId} onOpenChange={open => { if (!open) { setSelectedId(null); setDetails(null); setPreviewUrl(null) } }}>
      <DialogContent className="max-w-4xl max-h-[90vh] overflow-y-auto">
        <DialogHeader><DialogTitle>{details?.candidate_name ?? 'Candidate profile'}</DialogTitle></DialogHeader>
        {detailLoading || !details ? <div className="py-10 text-center text-sm text-muted-foreground">Loading candidate profile…</div> : <div className="space-y-5">
          <div className="flex flex-wrap items-center gap-2">
            {selectedActiveEngagements.length ? <span className="rounded-full bg-amber-500/10 text-amber-700 px-3 py-1 text-xs font-semibold"><Lock className="inline h-3 w-3 mr-1"/>Engaged in {selectedActiveEngagements.length} JD assignment{selectedActiveEngagements.length > 1 ? 's' : ''}</span> : <span className="rounded-full bg-emerald-500/10 text-emerald-700 px-3 py-1 text-xs font-semibold"><CheckCircle2 className="inline h-3 w-3 mr-1"/>Available</span>}
            <span className="text-xs text-muted-foreground">Added {formatDate(details.created_at)}</span>
          </div>
          <section className="space-y-3"><h3 className="text-sm font-semibold">Contact & personal details</h3><div className="grid gap-3 sm:grid-cols-2 text-sm">
            <div className="flex items-center gap-2"><Phone className="h-4 w-4 text-muted-foreground"/>{details.mobile_number}</div><div className="flex items-center gap-2"><Mail className="h-4 w-4 text-muted-foreground"/>{details.email_address}</div>
            {details.current_location && <div className="flex items-center gap-2"><MapPin className="h-4 w-4 text-muted-foreground"/>Current: {details.current_location}</div>}
            {details.preferred_location && <div className="flex items-center gap-2"><MapPin className="h-4 w-4 text-muted-foreground"/>Preferred: {details.preferred_location}</div>}
            {details.date_of_birth && <div>DOB: {formatDate(details.date_of_birth)}</div>}{details.pan_number && <div>PAN: {details.pan_number}</div>}
          </div></section>
          <Separator />
          <section className="space-y-3"><h3 className="text-sm font-semibold">Professional profile</h3><div className="grid gap-3 sm:grid-cols-2 text-sm">
            <div className="flex items-center gap-2"><Briefcase className="h-4 w-4 text-muted-foreground"/>Total experience: {details.total_experience ?? '—'} years</div>
            <div>Relevant experience: {details.relevant_experience ?? '—'} years</div>
            <div className="flex items-center gap-2"><Building2 className="h-4 w-4 text-muted-foreground"/>Current employer: {details.current_employer || '—'}</div>
            <div className="flex items-center gap-2"><GraduationCap className="h-4 w-4 text-muted-foreground"/>Qualification: {details.highest_qualification || '—'}{details.university ? ` · ${details.university}` : ''}{details.passing_year ? ` · ${details.passing_year}` : ''}</div>
            <div>Current CTC: {details.current_ctc != null ? formatCTC(details.current_ctc) : '—'}</div><div>Expected CTC: {details.expected_ctc != null ? formatCTC(details.expected_ctc) : '—'}</div>
            <div>Notice period: {details.notice_period != null ? `${details.notice_period} days` : '—'}</div><div>Can join within: {details.can_join_within != null ? `${details.can_join_within} days` : '—'}</div>
          </div>
          {!!details.skills?.length && <div className="flex flex-wrap gap-1.5">{details.skills.map(skill => <span key={skill} className="rounded-full bg-primary/10 text-primary px-2.5 py-1 text-xs">{skill}</span>)}</div>}
          {!!details.tags?.length && <div className="flex flex-wrap gap-1.5">{details.tags.map(tag => <span key={tag} className="rounded-full bg-muted px-2.5 py-1 text-xs">{tag}</span>)}</div>}
          {details.notes && <div className="rounded-lg bg-muted/40 p-3 text-sm"><p className="text-xs font-semibold text-muted-foreground mb-1">Candidate notes</p>{details.notes}</div>}
          </section>
          <Separator />
          <section className="space-y-3"><div><h3 className="text-sm font-semibold">Active role / requirement mapping</h3><p className="text-xs text-muted-foreground">Shows current and historical JD/requirement assignments. Rejected assignments release the candidate for new opportunities.</p></div>
            {selectedEngagements.length === 0 ? <p className="text-sm text-muted-foreground rounded-lg border p-3">This candidate is not currently assigned to any JD or requirement.</p> : <div className="space-y-2">{selectedEngagements.map(item => <div key={item.id} className="rounded-lg border p-3 space-y-1"><div className="flex flex-wrap items-center justify-between gap-2"><p className="font-semibold text-sm">{item.requirement_title || 'Untitled requirement'}</p><span className="rounded-full bg-amber-500/10 text-amber-700 px-2 py-1 text-xs">{item.status.replace(/_/g, ' ')}</span></div><div className="text-xs text-muted-foreground">FG ID: {item.fg_id || '—'} · Submitted: {formatDate(item.submission_date)} · Owner: {item.engagement_owner_name || '—'} ({item.engagement_owner_role || 'user'})</div>{item.outcome_reason && <p className="text-xs text-amber-700">Reason: {item.outcome_reason}</p>}</div>)}</div>}
          </section>
          <Separator />
          <section className="space-y-3"><h3 className="text-sm font-semibold">Resume & documents</h3>
            {details.resume_url && <div className="flex flex-wrap items-center justify-between gap-2 rounded-lg border p-3"><div className="flex items-center gap-2 text-sm"><FileText className="h-4 w-4 text-primary"/><span>Primary resume</span></div><div className="flex gap-2"><Button size="sm" variant="outline" disabled={fileBusy === details.resume_url} onClick={() => void viewFile('resumes', details.resume_url!, 'Resume')}><Eye className="h-3.5 w-3.5 mr-1.5"/>View</Button><Button size="sm" variant="outline" disabled={fileBusy === details.resume_url} onClick={() => void downloadFile('resumes', details.resume_url!, 'Resume')}><Download className="h-3.5 w-3.5 mr-1.5"/>Download</Button></div></div>}
            {[...resumeDocs, ...otherDocs].map(doc => <div key={doc.id} className="flex flex-wrap items-center justify-between gap-2 rounded-lg border p-3"><div className="flex items-center gap-2 text-sm"><FileText className="h-4 w-4 text-primary"/><div><p className="font-medium">{doc.document_name}</p><p className="text-xs text-muted-foreground">{doc.document_type.replace(/_/g, ' ')} · {formatDate(doc.created_at)}</p></div></div><div className="flex gap-2"><Button size="sm" variant="outline" disabled={fileBusy === doc.file_url} onClick={() => void viewFile('candidate-documents', doc.file_url, doc.document_name)}><Eye className="h-3.5 w-3.5 mr-1.5"/>View</Button><Button size="sm" variant="outline" disabled={fileBusy === doc.file_url} onClick={() => void downloadFile('candidate-documents', doc.file_url, doc.document_name)}><Download className="h-3.5 w-3.5 mr-1.5"/>Download</Button></div></div>)}
            {!details.resume_url && documents.length === 0 && <p className="text-sm text-muted-foreground rounded-lg border p-3">No resume or documents are attached to this candidate.</p>}
          </section>
          {previewUrl && <section className="space-y-2"><div className="flex items-center justify-between"><h3 className="text-sm font-semibold">Document viewer · {previewName}</h3><Button size="sm" variant="ghost" onClick={() => setPreviewUrl(null)}><X className="h-4 w-4 mr-1"/>Close viewer</Button></div><iframe title={`Preview ${previewName}`} src={previewUrl} className="w-full h-[520px] rounded-lg border bg-white" /></section>}
        </div>}
      </DialogContent>
    </Dialog>
    <CandidateFormDialog open={addOpen} onOpenChange={setAddOpen} onSaved={(_candidate: Candidate) => { void load(true) }} />
  </div>
}
