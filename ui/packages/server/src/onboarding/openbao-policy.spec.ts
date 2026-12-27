import { describe, it, expect } from 'vitest';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

/**
 * OnboardingStore reads and writes system/marketplace-ui/onboarding and
 * system/admin. Without these grants every read is a 403 and the device sits on
 * "waking up" forever, so the policy and the role carrying it are pinned here.
 * OpenBao's reconciler applies the openbao-reconcile ConfigMap generated in the
 * openbao overlay, five levels up from packages/server/src/onboarding.
 */
const OVERLAY = join(__dirname, '../../../../../apps/openbao/overlays/librepod');
const read = (path: string) => readFileSync(join(OVERLAY, path), 'utf8');
const role = (file: string) => JSON.parse(read(`roles/${file}`)) as Record<string, string[]>;

function capabilities(policy: string, path: string): string[] {
  const block = policy.match(new RegExp(`path "${path.replace(/\*/g, '\\*')}"\\s*\\{([^}]*)\\}`));
  return block ? [...block[1].matchAll(/"(\w+)"/g)].map((m) => m[1]) : [];
}

describe('marketplace-ui access to OpenBao system/', () => {
  const policy = read('policies/marketplace-ui-system.hcl');

  it.each(['system/data/marketplace-ui/*', 'system/data/admin'])('%s: create, update and read', (path) => {
    expect(capabilities(policy, path)).toEqual(expect.arrayContaining(['create', 'update', 'read']));
  });

  it("the marketplace-ui role carries it, bound to marketplace-ui's ServiceAccount", () => {
    expect(role('marketplace-ui.json')).toMatchObject({
      bound_service_account_names: ['marketplace-ui'],
      bound_service_account_namespaces: ['marketplace-ui'],
      token_policies: expect.arrayContaining(['marketplace-ui-system']),
    });
  });
});

describe('the openbao-reconcile ConfigMap', () => {
  const generator = read('kustomization.yaml');
  const roles = readdirSync(join(OVERLAY, 'roles'));

  it.each(roles)('carries %s and every policy it names', (file) => {
    expect(generator).toContain(`roles/${file}`);
    for (const policy of role(file).token_policies) expect(generator).toContain(`policies/${policy}.hcl`);
  });

  // Only self-init writes librepod-admin, and the reconciler is denied writing
  // it: such a file would fail every pass.
  it('never names librepod-admin', () => {
    expect(generator).not.toContain('librepod-admin');
  });
});
