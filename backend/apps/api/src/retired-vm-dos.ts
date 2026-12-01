import { DurableObject } from "cloudflare:workers"

/**
 * Retired Cloud VM Durable Objects: the team VM record (TeamVmDO, migration v10) and Auto mode's chat moves to a
 * Cloud machine (AutoSessionDO, AutoSessionIndexDO, migration v22). Their code is deleted; these classes only keep
 * the namespaces and rows without a `deleted_classes` migration, which would erase them (same as
 * cloud-do-retired.ts). Nothing routes here; any call answers 410.
 */
const gone = (what: string) => new Response(`${what} is retired`, { status: 410 })

export class TeamVmDO extends DurableObject {
  override async fetch(): Promise<Response> {
    return gone("the team VM")
  }
}

export class AutoSessionDO extends DurableObject {
  override async fetch(): Promise<Response> {
    return gone("Auto mode")
  }
}

export class AutoSessionIndexDO extends DurableObject {
  override async fetch(): Promise<Response> {
    return gone("Auto mode")
  }
}
