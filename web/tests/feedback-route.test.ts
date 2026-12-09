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
    // Bun's multipart parser replaces a part's declared Content-Type with one guessed from the filename
    // (evil.html reads back as text/html), which Node (the route's runtime) never does; hand the route the
    // form as sent, so the test checks the route's sanitizing and not Bun's parser.
    const req = new Request("https://cmux.test/api/feedback", { method: "POST", body: form });
    Object.defineProperty(req, "formData", { value: async () => form });

    const res = await POST(req);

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
