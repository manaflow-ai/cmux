const priorVercel = process.env.VERCEL;

import { afterAll, afterEach, describe, expect, mock, test } from "bun:test";
import {
  checkRateLimit,
  installVercelFirewallMock,
} from "./vercel-firewall-mock";

const sendEmail = mock(async (_email: unknown) => ({ data: { id: "email-1" }, error: null }));

installVercelFirewallMock();

mock.module("resend", () => ({
  Resend: class {
    readonly emails = { send: sendEmail };
  },
}));

const { POST } = await import("../app/api/feedback/route");

afterEach(() => {
  checkRateLimit.mockClear();
  checkRateLimit.mockResolvedValue({ rateLimited: false, error: null });
  sendEmail.mockClear();
  if (priorVercel === undefined) {
    delete process.env.VERCEL;
  } else {
    process.env.VERCEL = priorVercel;
  }
});

afterAll(() => {
  restoreEnv("VERCEL", priorVercel);
});

describe("feedback route", () => {
  test("fails open when the Vercel firewall rule is missing", async () => {
    // A deleted rule is an operator action (no limit wanted), not an outage.
    process.env.VERCEL = "1";
    checkRateLimit.mockResolvedValue({ rateLimited: false, error: "not-found" });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true });
    expect(sendEmail).toHaveBeenCalled();
  });

  test("fails closed when the Vercel firewall check errors", async () => {
    process.env.VERCEL = "1";
    checkRateLimit.mockResolvedValue({ rateLimited: false, error: "firewall-unavailable" });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "service_unavailable" });
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("fails closed when the Vercel firewall check throws", async () => {
    process.env.VERCEL = "1";
    (checkRateLimit as unknown as {
      mockImplementation(next: () => Promise<never>): void;
    }).mockImplementation(async () => {
      throw new Error("firewall transport down");
    });

    const res = await POST(feedbackRequest());

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "service_unavailable" });
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("accepts video attachments", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "Attached a screen recording.");
    form.append("attachments", new File([new Uint8Array([0, 1, 2, 3])], "repro.mp4", { type: "video/mp4" }));
    form.append("attachments", new File([new Uint8Array([4, 5, 6, 7])], "repro.mov", { type: "video/quicktime" }));

    const res = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: form }));

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true });
    expect(sendEmail).toHaveBeenCalled();
  });

  test("accepts feedback up to 12,000 characters and rejects longer reports", async () => {
    const accepted = new FormData();
    accepted.set("email", "user@example.test");
    accepted.set("message", "x".repeat(12_000));
    const acceptedResponse = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: accepted }));
    expect(acceptedResponse.status).toBe(200);

    sendEmail.mockClear();
    const rejected = new FormData();
    rejected.set("email", "user@example.test");
    rejected.set("message", "x".repeat(12_001));
    const rejectedResponse = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: rejected }));
    expect(rejectedResponse.status).toBe(400);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("uses the iOS version and build in the subject and discloses safe metadata", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "A private message that should remain in the body.");
    form.set("buildType", "ios-debug");
    form.set("channel", "nightly");
    form.set("appVersion", "1.2.3");
    form.set("appBuild", "456");
    form.set("iosVersion", "27.2");
    form.set("deviceModel", "iPhone17,4");
    form.set("locale", "en-US");
    form.set("pairedMacAppVersion", "cmux-tui 0.8.1");
    form.set("connectionState", "Connected");
    form.set("recentErrorCodes", "unavailable,timeout");
    form.append("attachments", new File([new Uint8Array([1, 2, 3])], "private-screen.png", { type: "image/png" }));

    const res = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: form }));

    expect(res.status).toBe(200);
    const sent = sendEmail.mock.calls[0]?.[0] as { subject?: string; text?: string; html?: string; attachments: { filename: string }[] };
    expect(sent.subject).toBe("cmux feedback [iOS 1.2.3 build 456]");
    expect(sent.text).toContain("iOS version: 27.2");
    expect(sent.text).toContain("Device model: iPhone17,4");
    expect(sent.text).toContain("Paired Mac app version: cmux-tui 0.8.1");
    expect(sent.text).toContain("Recent non-content error codes: unavailable,timeout");
    expect(sent.text).toContain("Attachment 1 (image/png, 3 bytes)");
    expect(sent.text).not.toContain("private-screen.png");
    expect(sent.html).not.toContain("private-screen.png");
    expect(sent.attachments[0]?.filename).toBe("private-screen.png");
  });

  test("keeps the Mac feedback body and attachment filename unchanged", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "A Mac report with a screenshot.");
    form.set("buildType", "beta");
    form.set("appVersion", "0.64.13");
    form.set("appBuild", "6413");
    form.set("osVersion", "macOS 15.7");
    form.set("locale", "en-US");
    form.set("hardwareModel", "MacBookPro18,3");
    form.append("attachments", new File([new Uint8Array([1, 2, 3])], "screenshot.png", { type: "image/png" }));

    const res = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: form }));

    expect(res.status).toBe(200);
    const sent = sendEmail.mock.calls[0]?.[0] as {
      subject?: string;
      text?: string;
      html?: string;
    };
    expect(sent.subject).toBe("cmux feedback from user@example.test [beta v0.64.13]: A Mac report with a screenshot.");
    expect(sent.text).toContain("macOS: macOS 15.7");
    expect(sent.text).toContain("- screenshot.png (image/png, 3 bytes)");
    expect(sent.text).not.toContain("iOS version:");
    expect(sent.html).toContain("<strong>macOS:</strong> macOS 15.7");
    expect(sent.html).toContain("screenshot.png (image/png, 3 bytes)");
  });

  test("rejects unsupported attachment types", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "Attached an unsupported file.");
    form.append("attachments", new File([new Uint8Array([1, 2, 3])], "notes.pdf", { type: "application/pdf" }));

    const res = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: form }));

    expect(res.status).toBe(415);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("rejects empty attachments", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "Attached an empty clip.");
    form.append("attachments", new File([], "empty.mp4", { type: "video/mp4" }));

    const res = await POST(new Request("https://cmux.test/api/feedback", { method: "POST", body: form }));

    expect(res.status).toBe(400);
    expect(sendEmail).not.toHaveBeenCalled();
  });

  test("sanitizes attachment filenames and enforces matching extension", async () => {
    const form = new FormData();
    form.set("email", "user@example.test");
    form.set("message", "Filename safety check.");
    form.append("attachments", new File([new Uint8Array([1, 2, 3])], "../../\u202eevil.html", { type: "video/mp4" }));

    // Bun's multipart parser types a part by its filename (.html reads back text/html) where Node's keeps
    // the part's Content-Type, so the route gets the form as sent: the test is about the route, not Bun.
    const request = new Request("https://cmux.test/api/feedback", { method: "POST", body: form });
    Object.defineProperty(request, "formData", { value: async () => form });
    const res = await POST(request);

    expect(res.status).toBe(200);
    expect(sendEmail).toHaveBeenCalled();
    const sent = sendEmail.mock.calls[0]?.[0] as { attachments?: Array<{ filename: string }> };
    expect(sent.attachments?.[0]?.filename).toBe("evil.mp4");
  });
});

function feedbackRequest(): Request {
  const form = new FormData();
  form.set("email", "user@example.test");
  form.set("message", "The app crashed while opening a workspace.");
  return new Request("https://cmux.test/api/feedback", {
    method: "POST",
    body: form,
  });
}

function restoreEnv(key: string, value: string | undefined): void {
  if (value === undefined) {
    delete process.env[key];
    return;
  }
  process.env[key] = value;
}
