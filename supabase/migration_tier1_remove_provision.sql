-- Item 52: remove provision_voting_entitlements (F9 / Option C).
--
-- Why: the batch-provision RPC creates VOTING entitlements with channel_sent='NONE'
-- and a server-side raw hash nobody holds. tokens-dispatch then refuses those
-- members ("Already has an unused VOTING token"), so provisioned members can
-- never receive a digital voting link — a provision-then-dispatch dead end
-- (pentest finding F9, live-confirmed 2026-12-18). Digital links are issued
-- exclusively via tokens-dispatch; paper entitlements are created lazily by
-- check_in_paper_voter. ensure_voting_entitlement is RETAINED (used by both).
--
-- Idempotent: a fresh baseline rebuild (schema.sql with the RPC removed) has
-- nothing to drop; the hosted DB (which has the RPC from Wave 8) drops both
-- the private implementation and the public service_role wrapper.

DROP FUNCTION IF EXISTS public.provision_voting_entitlements(uuid[], uuid);
DROP FUNCTION IF EXISTS private.provision_voting_entitlements(uuid[], uuid);