import CmuxNextPages
import CmuxNextSettings
import Foundation

extension AddDevicePageProvider {
    func snapshotJSON() -> JSONValue {
        let hosts: [JSONValue] = model.available.map { item in
            let detail = [item.os, item.fromSSHConfig ? "~/.ssh/config" : item.address]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return .object([
                "id": .string(item.id),
                "name": .string(item.name),
                "address": .string(item.address),
                "detail": .string(detail),
            ])
        }

        let isLoading: Bool
        let isUnavailable: Bool
        switch model.candidates {
        case .loading:
            isLoading = true
            isUnavailable = false
        case .loaded:
            isLoading = false
            isUnavailable = false
        case .unavailable:
            isLoading = false
            isUnavailable = true
        }

        var object: [String: JSONValue] = [
            "screen": .string(activeScreen),
            "canGoBackFromPair": .bool(canGoBackFromPair),
            "offersInvite": .bool(model.offersInvite),
            "signedOutCommand": .string(AddDevicePlatform.macOrLinux.setupLine ?? ""),
            "platform": .string(model.platform.rawValue),
            "candidatesLoading": .bool(isLoading),
            "candidatesUnavailable": .bool(isUnavailable),
            "hosts": .array(hosts),
            "canInstallTailscale": .bool(model.canInstallTailscale),
        ]
        if let setupLine = model.platform.setupLine {
            object["platformCommand"] = .string(setupLine)
        }
        if let error = model.pairingCodeError {
            object["pairingCodeError"] = .string(error)
        }
        if let problem = model.networkProblem {
            object["networkProblem"] = .string(problem)
        }
        if activeScreen == "pair", let inviteModel {
            object["invite"] = inviteJSON(inviteModel)
        }
        return .object(object)
    }

    private func inviteJSON(_ inviteModel: PairInviteModel) -> JSONValue {
        let step = inviteModel.step(now: now())
        switch step {
        case .introduction:
            return .object([
                "kind": .string("introduction"),
                "reuse": .string(PairInviteStrings.reuse),
                "network": .string(PairInviteStrings.network),
                "createCode": .string(PairInviteStrings.createCode),
            ])
        case .minting:
            return .object(["kind": .string("minting")])
        case let .showing(invite):
            var fields: [String: JSONValue] = [
                "kind": .string("showing"),
                "code": .string(invite.displayCode),
                "line": .string(invite.line),
                "installLine": .string(invite.installLine),
                "expiresAtMs": .number(invite.expiresAt.timeIntervalSince1970 * 1000),
            ]
            if let qrDataUrl = qrDataURL(for: invite.qrPayload, qr: inviteModel.qr) {
                fields["qrDataUrl"] = .string(qrDataUrl)
            }
            return .object(fields)
        case .lookingUp:
            return .object(["kind": .string("lookingUp")])
        case let .review(_, found):
            return reviewJSON(kind: "review", found: found, approver: inviteModel.approver, error: nil)
        case let .approving(_, found):
            return reviewJSON(kind: "approving", found: found, approver: inviteModel.approver, error: nil)
        case let .approveFailed(_, found, reject):
            return reviewJSON(kind: "approveFailed", found: found, approver: inviteModel.approver, error: reject)
        case let .paired(name):
            return .object([
                "kind": .string("paired"),
                "machineName": .string(name),
            ])
        case .voided:
            return .object(["kind": .string("voided"), "message": .string(PairInviteStrings.voided)])
        case .expired:
            return .object(["kind": .string("expired"), "message": .string(PairInviteStrings.expired)])
        case .lost:
            return .object(["kind": .string("lost"), "message": .string(PairInviteStrings.lost)])
        case .signedOut:
            return .object(["kind": .string("signedOut"), "message": .string(PairInviteStrings.signedOut)])
        case let .failed(text):
            return .object(["kind": .string("failed"), "message": .string(text)])
        }
    }

    private func reviewJSON(kind: String, found: PairingCandidate, approver: ServerModel, error: String?) -> JSONValue {
        var fields: [String: JSONValue] = [
            "kind": .string(kind),
            "machineName": .string(found.name),
            "facts": .string(PairInviteCard.facts(found)),
            "words": .array(found.words.map(JSONValue.string)),
            "canApprove": .bool(approver.canApprove),
            "runChief": .bool(approver.approval.runChief),
        ]
        if let error {
            fields["error"] = .string(error)
        }
        return .object(fields)
    }

    private func qrDataURL(for payload: String, qr: (String) -> Data?) -> String? {
        if let cached = cachedQR, cached.payload == payload {
            return cached.dataUrl
        }
        let dataUrl = qr(payload).map { "data:image/png;base64,\($0.base64EncodedString())" }
        cachedQR = (payload, dataUrl)
        return dataUrl
    }

    static func screenName(for screen: AddDeviceModel.Screen) -> String {
        switch screen {
        case .home: "home"
        case .enterCode: "enterCode"
        case .installNewDevice: "installNewDevice"
        case .network: "network"
        }
    }

    static func modelFingerprint(_ model: AddDeviceModel) -> String {
        "\(model.screen)|\(model.offersInvite)|\(model.platform)|\(model.candidates)|\(model.pairingCodeError ?? "")"
    }
}
