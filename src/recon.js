// Recon data layer. Reads go through row level security; every change goes
// through a database function that checks the role and the stage order and
// stamps who and when on the server. Nothing here can skip a rule.
import { supabase } from './staff.js';

const VEHICLE_COLS = 'id, stock, vin, year, make, model, trim_level, stage, stage_entered_at, source, archived_at, exit_outcome, created_at';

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

export async function getReconVehicle(stock) {
  return supabase.from('recon_vehicles').select(VEHICLE_COLS).eq('stock', stock).maybeSingle();
}

export async function listVehicleEvents(vehicleId) {
  return supabase
    .from('recon_stage_events')
    .select('id, event_type, from_stage, to_stage, actor_name, note, created_at')
    .eq('vehicle_id', vehicleId)
    .order('created_at', { ascending: false })
    .order('id', { ascending: false });
}

export async function listVehicleItems(vehicleId) {
  return supabase
    .from('recon_work_items')
    .select('id, description, kind, parts_cost, labor_cost, status, created_at')
    .eq('vehicle_id', vehicleId)
    .order('created_at', { ascending: true });
}

export async function moveReconStage(vehicleId, toStage, note) {
  return supabase.rpc('recon_move_stage', { p_vehicle: vehicleId, p_to: toStage, p_note: note ?? null });
}

export async function addReconVehicle({ stock, vin, year, make, model, trim }) {
  return supabase.rpc('recon_add_vehicle', {
    p_stock: stock,
    p_vin: vin || null,
    p_year: year ? Number(year) : null,
    p_make: make || null,
    p_model: model || null,
    p_trim: trim || null,
  });
}
