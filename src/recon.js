// Recon data layer. Reads go through row level security; every change goes
// through a database function that checks the role and the stage order and
// stamps who and when on the server. Nothing here can skip a rule.
import { supabase } from './staff.js?v=7c7ac10';

const VEHICLE_COLS = 'id, stock, vin, year, make, model, trim_level, stage, stage_entered_at, source, archived_at, exit_outcome, exited_at, created_at, store_id';

// Stores the signed-in user can see (admins: all; everyone else: their assignments).
export async function listStores() {
  return supabase
    .from('stores')
    .select('id, code, name, short_name, address, phone, website, logo_path')
    .eq('active', true)
    .order('id', { ascending: true });
}

export async function listReconVehicles() {
  return supabase
    .from('recon_vehicles')
    .select(VEHICLE_COLS)
    .is('archived_at', null)
    .is('exit_outcome', null)
    .order('stage_entered_at', { ascending: true })
    .limit(2000);
}

// Shop, Approver, and Admin only. Sales gets an empty list from the database.
export async function listPendingItems() {
  return supabase.from('recon_work_items').select('vehicle_id').eq('status', 'pending').limit(5000);
}

// Staff only (Sales gets an empty list from the database). Every line on every vehicle, all requests, for the totals.
export async function listItemCostRows() {
  return supabase.from('recon_work_items').select('vehicle_id, status, parts_cost, labor_cost').limit(10000);
}

// Stock numbers repeat across stores. With a store id the lookup is exact; without one,
// prefer the given store and then the lowest store id the user can see.
export async function getReconVehicle(stock, storeId = null, preferId = null) {
  let q = supabase.from('recon_vehicles').select(VEHICLE_COLS).eq('stock', stock);
  if (storeId) q = q.eq('store_id', storeId);
  const { data, error } = await q.order('store_id', { ascending: true }).limit(10);
  if (error) return { data: null, error };
  const rows = data || [];
  return { data: rows.find((r) => r.store_id === preferId) || rows[0] || null, error: null };
}

export async function listVehicleEvents(vehicleId) {
  return supabase
    .from('recon_stage_events')
    .select('id, event_type, from_stage, to_stage, actor_name, note, created_at, is_override')
    .eq('vehicle_id', vehicleId)
    .order('created_at', { ascending: false })
    .order('id', { ascending: false });
}

export async function listVehicleItems(vehicleId) {
  return supabase
    .from('recon_work_items')
    .select('id, description, kind, parts_cost, labor_cost, status, created_at, completed_at, completed_by_name, added_later, approval_sent_at')
    .eq('vehicle_id', vehicleId)
    .order('created_at', { ascending: true });
}

export async function moveReconStage(vehicleId, toStage, note) {
  return supabase.rpc('recon_move_stage', { p_vehicle: vehicleId, p_to: toStage, p_note: note ?? null });
}

export async function addReconVehicle({ stock, vin, year, make, model, trim }, storeId = null) {
  return supabase.rpc('recon_add_vehicle', {
    p_stock: stock,
    p_vin: vin || null,
    p_year: year ? Number(year) : null,
    p_make: make || null,
    p_model: model || null,
    p_trim: trim || null,
    p_store: storeId || null,
  });
}

export async function listVehicleApprovals(vehicleId) {
  return supabase
    .from('recon_approvals')
    .select('item_id, decision, decided_by, decided_by_name, decided_at, notes')
    .eq('vehicle_id', vehicleId)
    .order('decided_at', { ascending: true });
}

// Sales: approved and completed lines with the Required or Recommended flag, and no costs.
export async function listSalesWork(vehicleId) {
  return supabase.rpc('recon_vehicle_work', { p_vehicle: vehicleId });
}

export async function addWorkItem(vehicleId, it) {
  return supabase.rpc('recon_add_item', {
    p_vehicle: vehicleId, p_description: it.description, p_kind: it.kind, p_parts: it.parts, p_labor: it.labor,
  });
}

export async function updateWorkItem(itemId, it) {
  return supabase.rpc('recon_update_item', {
    p_item: itemId, p_description: it.description, p_kind: it.kind, p_parts: it.parts, p_labor: it.labor,
  });
}

export async function removeWorkItem(itemId) {
  return supabase.rpc('recon_remove_item', { p_item: itemId });
}

export async function completeWorkItem(itemId) {
  return supabase.rpc('recon_complete_item', { p_item: itemId });
}

export async function decideWorkItem(itemId, decision, note) {
  return supabase.rpc('recon_decide_item', { p_item: itemId, p_decision: decision, p_notes: note || null });
}

export async function markReconWholesale(vehicleId, note) {
  return supabase.rpc('recon_mark_wholesale', { p_vehicle: vehicleId, p_note: note || null });
}

// Saved items are plain table reads and writes; row level security allows Shop and Admin
// to create and edit, and only Admin to delete. The server stamps who and when.
export async function listSavedItems() {
  return supabase
    .from('recon_saved_items')
    .select('id, description, kind, parts_cost, labor_cost, updated_at')
    .order('description', { ascending: true })
    .limit(1000);
}

export async function createSavedItem(it) {
  return supabase.from('recon_saved_items').insert({
    description: it.description, kind: it.kind, parts_cost: it.parts, labor_cost: it.labor,
  });
}

export async function updateSavedItem(id, it) {
  return supabase.from('recon_saved_items').update({
    description: it.description, kind: it.kind, parts_cost: it.parts, labor_cost: it.labor,
  }).eq('id', id).select('id');
}

export async function deleteSavedItem(id) {
  return supabase.from('recon_saved_items').delete().eq('id', id).select('id');
}

// Vehicles waiting for approval, each with its open request, lines, and any decisions so far.
export async function listApprovalQueue(storeId = null) {
  let vq = supabase
    .from('recon_vehicles')
    .select(VEHICLE_COLS)
    .eq('stage', 'Pending Approval')
    .is('archived_at', null)
    .is('exit_outcome', null);
  if (storeId) vq = vq.eq('store_id', storeId);
  const vRes = await vq.order('stage_entered_at', { ascending: true });
  if (vRes.error) return { error: vRes.error };
  const vehicles = vRes.data || [];
  // Vehicles in another stage with lines added later that were sent for approval.
  const lateRes = await supabase
    .from('recon_work_items')
    .select('vehicle_id, request_id')
    .eq('status', 'pending')
    .not('approval_sent_at', 'is', null);
  if (lateRes.error) return { error: lateRes.error };
  const lateReqIds = [...new Set((lateRes.data || []).map((r) => r.request_id))];
  let openReqIds = new Set();
  if (lateReqIds.length) {
    const oRes = await supabase.from('recon_work_requests').select('id').eq('status', 'open').in('id', lateReqIds);
    if (oRes.error) return { error: oRes.error };
    openReqIds = new Set((oRes.data || []).map((r) => r.id));
  }
  const seen = new Set(vehicles.map((v) => v.id));
  const lateIds = [...new Set((lateRes.data || []).filter((r) => openReqIds.has(r.request_id)).map((r) => r.vehicle_id))].filter((id) => !seen.has(id));
  if (lateIds.length) {
    let lq = supabase
      .from('recon_vehicles')
      .select(VEHICLE_COLS)
      .in('id', lateIds)
      .neq('stage', 'Pending Approval')
      .is('archived_at', null)
      .is('exit_outcome', null);
    if (storeId) lq = lq.eq('store_id', storeId);
    const lRes = await lq;
    if (lRes.error) return { error: lRes.error };
    vehicles.push(...(lRes.data || []));
  }
  if (!vehicles.length) return { vehicles, requests: [], items: [], approvals: [] };
  const ids = vehicles.map((v) => v.id);
  const rRes = await supabase
    .from('recon_work_requests')
    .select('id, vehicle_id, requested_by_name, requested_at')
    .eq('status', 'open')
    .in('vehicle_id', ids);
  if (rRes.error) return { error: rRes.error };
  const reqIds = (rRes.data || []).map((r) => r.id);
  if (!reqIds.length) return { vehicles, requests: [], items: [], approvals: [] };
  const [iRes, aRes, allRes] = await Promise.all([
    supabase.from('recon_work_items')
      .select('id, vehicle_id, request_id, description, kind, parts_cost, labor_cost, status, created_at, added_later, approval_sent_at')
      .in('request_id', reqIds),
    supabase.from('recon_approvals')
      .select('item_id, decision, decided_by, decided_by_name, decided_at, notes')
      .in('request_id', reqIds),
    // Every line on these vehicles, all requests, for the totals.
    supabase.from('recon_work_items')
      .select('vehicle_id, status, parts_cost, labor_cost')
      .in('vehicle_id', ids),
  ]);
  if (iRes.error) return { error: iRes.error };
  if (aRes.error) return { error: aRes.error };
  if (allRes.error) return { error: allRes.error };
  return { vehicles, requests: rRes.data || [], items: iRes.data || [], approvals: aRes.data || [], allItems: allRes.data || [] };
}

export async function getReconMetrics(days = 30, storeId = null) {
  return supabase.rpc('recon_metrics', { p_days: days, p_store: storeId || null });
}

export async function adminMoveVehicle(vehicleId, to, reason) {
  return supabase.rpc('recon_admin_move', { p_vehicle: vehicleId, p_to: to, p_reason: reason || null });
}

// Admin only, used to find Wholesale units so they can be brought back.
export async function listWholesaleVehicles() {
  return supabase
    .from('recon_vehicles')
    .select(VEHICLE_COLS)
    .eq('exit_outcome', 'wholesale')
    .is('archived_at', null)
    .order('exited_at', { ascending: true })
    .limit(500);
}

export async function listArchivedVehicles() {
  return supabase.rpc('recon_archive_list');
}

export async function listVehicleQuotes(vehicleId) {
  return supabase.rpc('recon_vehicle_quotes', { p_vehicle: vehicleId });
}

// Approvers and Admins put a Wholesale vehicle back into the recon process. The reason is
// required and recorded in the history with the person and time, stamped by the server.
export async function returnFromWholesale(vehicleId, reason) {
  return supabase.rpc('recon_return_from_wholesale', { p_vehicle: vehicleId, p_reason: reason });
}

export async function restoreReconVehicle(vehicleId) {
  return supabase.rpc('recon_restore_vehicle', { p_vehicle: vehicleId });
}

export async function listItemNotes(vehicleId) {
  return supabase.rpc('recon_list_item_notes', { p_vehicle: vehicleId });
}

export async function addItemNote(itemId, body, mentionsCost) {
  return supabase.rpc('recon_add_item_note', {
    p_item: itemId,
    p_body: body,
    p_mentions_cost: Boolean(mentionsCost),
  });
}

export async function getMetricsStart() {
  return supabase.rpc('recon_metrics_start');
}

export async function setMetricsStart(start) {
  return supabase.rpc('recon_set_metrics_start', { p_start: start });
}

// Shop and Admin: one approval request for every pending line not sent yet. The vehicle
// stays in its stage. The server stamps who and when and sends the approver alert.
export async function sendApprovalRequest(vehicleId) {
  return supabase.rpc('recon_send_approval_request', { p_vehicle: vehicleId });
}

export async function decideAllItems(vehicleId, decision, notes) {
  return supabase.rpc('recon_decide_all', { p_vehicle: vehicleId, p_decision: decision, p_notes: notes || null });
}

export async function completeAllItems(vehicleId) {
  return supabase.rpc('recon_complete_all', { p_vehicle: vehicleId });
}
