// Wire contract for the unified Add a Device & Pair Another Machine React sheet
// (`cmux-page://cmux.add-device/`, bridged by AddDevicePageProvider.swift).

export const AddDeviceOps = {
  ready: "cmux.addDevice.ready",
  state: "cmux.addDevice.state",
  changes: "cmux.addDevice.changes",
  close: "cmux.addDevice.close",
  navigate: "cmux.addDevice.navigate",
  setPlatform: "cmux.addDevice.setPlatform",
  copy: "cmux.addDevice.copy",
  submitCode: "cmux.addDevice.submitCode",
  addComputer: "cmux.addDevice.addComputer",
  addByName: "cmux.addDevice.addByName",
  installTailscale: "cmux.addDevice.installTailscale",
  signIn: "cmux.addDevice.signIn",
  inviteNewCode: "cmux.addDevice.invite.newCode",
  inviteConfirm: "cmux.addDevice.invite.confirm",
} as const;

export type AddDeviceScreen = "home" | "pair" | "enterCode" | "installNewDevice" | "network";
export type AddDevicePlatformId = "macOrLinux" | "windows" | "phone";

export interface DiscoveredHost {
  id: string;
  name: string;
  address: string;
  detail: string;
}

export type PairInvitePhase =
  | { kind: "introduction"; reuse: string; network: string; createCode: string }
  | { kind: "minting" }
  | {
      kind: "showing";
      code: string;
      line: string;
      installLine: string;
      qrDataUrl?: string;
      expiresAtMs: number;
    }
  | { kind: "lookingUp" }
  | {
      kind: "review" | "approving" | "approveFailed";
      machineName: string;
      facts: string;
      words: string[];
      canApprove: boolean;
      runChief: boolean;
      error?: string;
    }
  | { kind: "paired"; machineName: string }
  | { kind: "voided"; message: string }
  | { kind: "expired"; message: string }
  | { kind: "lost"; message: string }
  | { kind: "signedOut"; message: string }
  | { kind: "failed"; message: string };

export interface AddDeviceSnapshot {
  screen: AddDeviceScreen;
  canGoBackFromPair: boolean;
  offersInvite: boolean;
  signedOutCommand: string;
  platform: AddDevicePlatformId;
  platformCommand?: string;
  pairingCodeError?: string;
  candidatesLoading: boolean;
  candidatesUnavailable: boolean;
  hosts: DiscoveredHost[];
  networkProblem?: string;
  canInstallTailscale: boolean;
  invite?: PairInvitePhase;
}
