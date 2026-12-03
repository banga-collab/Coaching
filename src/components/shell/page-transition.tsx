"use client";

import { usePathname } from "next/navigation";
import type { ReactNode } from "react";

/**
 * Animation d'entrée de chaque page : la clé change avec l'adresse,
 * le contenu rejoue l'animation « page-enter » (voir globals.css) à chaque navigation.
 */
export function PageTransition({ children }: { children: ReactNode }) {
  const pathname = usePathname();
  return (
    <div key={pathname} className="page-enter">
      {children}
    </div>
  );
}
