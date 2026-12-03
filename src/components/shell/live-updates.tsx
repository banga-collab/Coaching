"use client";

import { useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import { CalendarCheck2, X } from "lucide-react";
import { browserClient } from "@/lib/supabase/browser";

type Ev = { table: string; op: "insert" | "update" | "delete"; by?: string | null };

const DEMO = process.env.NEXT_PUBLIC_DEMO === "1";
const POLL_MS = 4000;
const TABLES = ["sessions", "booking_requests", "class_bookings", "group_classes", "notifications"];

/** Message affiché pour un changement fait par quelqu'un d'autre */
function messageFor(e: Ev, role: string): string | null {
  if (e.table === "sessions" && e.op === "insert") return role === "client" ? "Nouvelle séance dans ton planning" : "Nouvelle séance réservée";
  if (e.table === "sessions" && e.op === "update") return role === "client" ? "Ta séance a été mise à jour" : "Planning mis à jour";
  if (e.table === "sessions" && e.op === "delete") return "Une séance a été retirée";
  if (e.table === "booking_requests" && e.op === "insert") return "Nouvelle demande de réservation";
  if (e.table === "class_bookings" && e.op === "insert") return "Nouvelle inscription à un cours";
  if (e.table === "class_bookings" && e.op === "delete") return "Une inscription à un cours a été annulée";
  return null;
}

const typing = () => {
  const el = document.activeElement;
  return !!el && (el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT" || (el as HTMLElement).isContentEditable);
};

/**
 * Réservations et séances en direct pour les coachs et les adhérents :
 * la page se met à jour dès qu'une séance, une demande ou une inscription change, sans recharger.
 * Vraie base : Supabase Realtime (les droits d'accès s'appliquent). Démo : petit compteur interrogé toutes les 4 s.
 */
export function LiveUpdates({ me, role }: { me: string; role: string }) {
  const router = useRouter();
  const [toast, setToast] = useState<string | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const pendingRefresh = useRef(false);

  useEffect(() => {
    let stopped = false;
    const refresh = () => {
      if (typing()) {
        // Ne pas déranger une saisie en cours : on rafraîchit dès que le champ est quitté
        pendingRefresh.current = true;
        return;
      }
      pendingRefresh.current = false;
      router.refresh();
    };
    const onBlur = () => pendingRefresh.current && setTimeout(refresh, 150);
    document.addEventListener("focusout", onBlur);

    const show = (msg: string) => {
      setToast(msg);
      if (timer.current) clearTimeout(timer.current);
      timer.current = setTimeout(() => setToast(null), 5000);
    };
    const handle = (events: Ev[]) => {
      if (!events.length) return;
      const others = events.filter((e) => e.by !== me);
      const msg = others.map((e) => messageFor(e, role)).find(Boolean);
      if (msg) show(msg);
      refresh();
    };

    // Vraie base : temps réel Supabase
    const sb = !DEMO ? browserClient() : null;
    if (sb) {
      let debounce: ReturnType<typeof setTimeout> | null = null;
      let batch: Ev[] = [];
      const ch = sb.channel(`live-${me}`);
      for (const table of TABLES) {
        ch.on("postgres_changes", { event: "*", schema: "public", table }, (p) => {
          batch.push({ table, op: p.eventType === "INSERT" ? "insert" : p.eventType === "UPDATE" ? "update" : "delete" });
          if (debounce) clearTimeout(debounce);
          debounce = setTimeout(() => {
            handle(batch);
            batch = [];
          }, 600);
        });
      }
      ch.subscribe();
      return () => {
        document.removeEventListener("focusout", onBlur);
        void sb.removeChannel(ch);
      };
    }

    // Démo : interrogation du compteur de changements
    let v = 0;
    const poll = async () => {
      if (stopped || document.visibilityState !== "visible") return;
      try {
        const r = await fetch(`/api/live?since=${v}`, { cache: "no-store" });
        if (!r.ok) return;
        const d = (await r.json()) as { v?: number; events?: Ev[] };
        if (typeof d.v !== "number") return;
        if (v && d.v !== v) handle(d.events ?? []);
        v = d.v;
      } catch {
        // réseau indisponible : on réessaie au prochain tour
      }
    };
    void poll();
    const id = setInterval(poll, POLL_MS);
    const onVisible = () => document.visibilityState === "visible" && void poll();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      stopped = true;
      clearInterval(id);
      document.removeEventListener("visibilitychange", onVisible);
      document.removeEventListener("focusout", onBlur);
    };
  }, [me, role, router]);

  if (!toast) return null;
  return (
    <div role="status" aria-live="polite" className="no-print fixed bottom-24 left-1/2 z-50 flex -translate-x-1/2 items-center gap-3 rounded-xl bg-ink px-4 py-3 text-sm font-medium text-white shadow-pop animate-fade-up lg:bottom-6">
      <CalendarCheck2 className="size-4 text-accent-400" />
      {toast}
      <button type="button" onClick={() => setToast(null)} className="-me-1 rounded-md p-1 text-white/70 hover:text-white" aria-label="Fermer">
        <X className="size-4" />
      </button>
    </div>
  );
}
