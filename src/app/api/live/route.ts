import { NextResponse, type NextRequest } from "next/server";
import { cookies } from "next/headers";
import { DEMO, demoLive } from "@/lib/demo";

export const dynamic = "force-dynamic";

/**
 * Mises à jour en direct, mode démo : renvoie le compteur de changements et les évènements
 * depuis `since`. Avec la vraie base, le navigateur écoute directement Supabase Realtime.
 */
export async function GET(req: NextRequest) {
  if (!DEMO) return NextResponse.json({ realtime: true });
  const jar = await cookies();
  if (!jar.get("demo_user")?.value) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const since = Number(req.nextUrl.searchParams.get("since") ?? 0);
  const live = demoLive();
  const events = since ? live.events.filter((e) => e.v > since).map(({ table, op, by }) => ({ table, op, by })) : [];
  return NextResponse.json({ v: live.v, events }, { headers: { "Cache-Control": "no-store" } });
}
