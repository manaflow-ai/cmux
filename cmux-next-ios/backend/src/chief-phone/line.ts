import { DurableObject } from "cloudflare:workers"

/**
 * One per Chief phone number (`idFromName(<E.164 number>)`): which user's hub the number rings. The carrier's
 * webhooks name only the number, so this is how a call finds its user; it holds the owner key and build space,
 * nothing else. A number is claimed by one owner until that owner releases it.
 */
export interface LineOwner {
  readonly ownerKey: string
  readonly space: string
}

export class ChiefPhoneLine extends DurableObject {
  /** Claims the number for `owner`: true when it was free or already theirs. */
  async claim(owner: LineOwner): Promise<boolean> {
    const held = await this.ctx.storage.get<LineOwner>("owner")
    if (held && (held.ownerKey !== owner.ownerKey || held.space !== owner.space)) return false
    await this.ctx.storage.put("owner", { ownerKey: owner.ownerKey, space: owner.space })
    return true
  }

  /** Lets the number go, only for its owner. */
  async release(owner: LineOwner): Promise<void> {
    const held = await this.ctx.storage.get<LineOwner>("owner")
    if (held && held.ownerKey === owner.ownerKey && held.space === owner.space) await this.ctx.storage.deleteAll()
  }

  async owner(): Promise<LineOwner | null> {
    return (await this.ctx.storage.get<LineOwner>("owner")) ?? null
  }
}
