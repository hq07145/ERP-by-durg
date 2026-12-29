import { redirect } from "next/navigation";
import { cache } from "react";
import type { AppRole, AppUser } from "@/types/business";
import { hasPermission } from "@/lib/permissions/authorization";
import { createServerSupabaseClient } from "@/lib/supabase/server";

export type AuthContext = {
  authUserId: string;
  user: AppUser;
  role: AppRole | null;
  roleKey: string | null;
  permissions: string[];
  businessName?: string;
};

export function normalizeRoleKey(name: string): string {
  return name.trim().toLowerCase().replace(/[\s-]+/g, "_");
}

// Cross-request module-level caching is intentionally disabled so role downgrades
// and revoked sessions take effect immediately on the next request.
// React.cache() still deduplicates getAuthContext() within a single render/request.
export function invalidateAuthCache(_authUserId?: string) {
  // No-op: no cross-request auth context cache is maintained.
}

export function setCachedAuthContext(_authUserId: string, _context: AuthContext) {
  // No-op: never cache unverified or cross-request auth contexts.
}

export function extractUserIdFromCookie(raw: string): { userId: string; exp: number } | null {
  try {
    let str = raw;
    if (str.startsWith("base64-")) {
      str = Buffer.from(str.slice(7), "base64url").toString("utf8");
    }
    const parsed = JSON.parse(str);
    const token =
      typeof parsed === "string"
        ? parsed
        : parsed.access_token || (Array.isArray(parsed) ? parsed[0] : null);

    if (token && typeof token === "string") {
      const parts = token.split(".");
      if (parts.length >= 2) {
        const payload = JSON.parse(Buffer.from(parts[1], "base64").toString("utf8"));
        if (payload?.sub) {
          return { userId: String(payload.sub), exp: Number(payload.exp || 0) };
        }
      }
    }

    if (parsed.user?.id) {
      return { userId: String(parsed.user.id), exp: Number(parsed.expires_at || 0) };
    }
    return null;
  } catch {
    return null;
  }
}

export function getRawAuthCookie(allCookies: { name: string; value: string }[]): string | null {
  const baseCookie = allCookies.find(
    (c) => c.name.startsWith("sb-") && c.name.endsWith("-auth-token")
  );
  if (baseCookie) return baseCookie.value;

  const chunk0 = allCookies.find(
    (c) => c.name.startsWith("sb-") && c.name.includes("-auth-token.0")
  );
  if (chunk0) {
    const baseName = chunk0.name.replace(/\.0$/, "");
    let combined = "";
    for (let i = 0; ; i++) {
      const chunk = allCookies.find((c) => c.name === `${baseName}.${i}`);
      if (!chunk) break;
      combined += chunk.value;
    }
    return combined || null;
  }
  return null;
}

export async function fetchAuthContextForUser(
  authUserId: string,
  supabaseClient?: any
): Promise<AuthContext | null> {
  // Always resolve the caller's own auth context through the zero-parameter,
  // auth.uid()-anchored SECURITY DEFINER RPC using the authenticated client.
  // Never bypass RLS with a service-role client or trust unverified cookies.
  const client = supabaseClient;
  if (!client || !authUserId) return null;

  const { data, error } = await client.rpc("get_my_auth_context");
  if (error || !data || typeof data !== "object") return null;

  const payload = data as {
    authUserId?: string;
    user?: AppUser | null;
    role?: AppRole | null;
    roleKey?: string | null;
    permissions?: unknown;
    businessName?: string;
  };

  // Defensive validation: ensure RPC result strictly matches the GoTrue-verified subject
  if (
    payload.authUserId !== authUserId ||
    !payload.user ||
    payload.user.auth_user_id !== authUserId ||
    payload.user.status !== "ACTIVE" ||
    !payload.role ||
    !payload.role.id ||
    !payload.role.name ||
    payload.role.business_id !== payload.user.business_id
  ) {
    return null;
  }

  const permissions = Array.isArray(payload.permissions)
    ? Array.from(
        new Set(
          payload.permissions.filter((p): p is string => typeof p === "string" && p.length > 0)
        )
      )
    : [];

  return {
    authUserId,
    user: payload.user,
    role: payload.role,
    roleKey: payload.roleKey ? normalizeRoleKey(payload.roleKey) : normalizeRoleKey(payload.role.name),
    permissions,
    businessName: payload.businessName || "SANKALP IRRIGATION",
  };
}

export const getAuthContext = cache(async function getAuthContext(): Promise<AuthContext | null> {
  // Always verify the incoming session cryptographically via Supabase Auth (GoTrue).
  // Never trust an unverified Base64-decoded JWT payload.sub from cookies.
  const supabase = await createServerSupabaseClient();
  if (!supabase) return null;

  const { data: authData, error: authError } = await supabase.auth.getUser();
  if (authError || !authData?.user?.id) return null;

  return await fetchAuthContextForUser(authData.user.id, supabase);
});

export async function requireAuthContext(): Promise<AuthContext> {
  const context = await getAuthContext();
  if (context) return context;

  const supabase = await createServerSupabaseClient();
  await supabase?.auth.signOut();
  redirect("/login?error=account_unavailable");
}

export async function requirePermission(
  context: AuthContext,
  permission: string,
): Promise<void> {
  if (!hasPermission({ permissions: context.permissions }, permission)) {
    redirect("/?error=forbidden");
  }
}

export async function requireManagerAuthContext(): Promise<AuthContext> {
  const context = await getAuthContext();
  if (!context) {
    const supabase = await createServerSupabaseClient();
    await supabase?.auth.signOut();
    redirect("/manager/login?error=account_unavailable");
  }

  const roleNameLower = context.role?.name?.toLowerCase() ?? "";
  const isManager = context.roleKey === "manager" || roleNameLower.includes("manager");

  if (!isManager) {
    redirect("/manager/login?error=manager_role_required");
  }

  return context;
}