// Settings > Updates: its own category with the updates rows and the Channels card, which draws
// every channel's track from the host's `cmux.settings.channels.state` and no text of its own.
import type { ReactNode } from "react";
import { QueryClientProvider } from "@tanstack/react-query";
import { afterAll, expect, test } from "bun:test";
import { mockChannels, mockGoBack } from "./mockChannels";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard, renderPage, run, settle } = await import("./testing");
const { useStore } = await import("./context");
const { ChannelsCard } = await import("./components/ChannelsCard");

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return <QueryClientProvider client={store.queryClient}>{children}</QueryClientProvider>;
}

const renderChannels = (focus: string | null = null, options?: Parameters<typeof renderCard>[1]) =>
  renderCard(
    <WithQuery>
      <ChannelsCard focus={focus} />
    </WithQuery>,
    options,
  );

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="channels"]');

test("Updates is its own category with the update rows; General has neither; ChannelsCard renders standalone", async () => {
  const page = await renderPage({ path: "/settings/updates" });
  await settle();
  expect(page.container.querySelector('[data-row-key="updates.channel"]')).not.toBeNull();
  page.unmount();
  const standalone = await renderChannels(null);
  expect(card(standalone.container)).not.toBeNull();
  standalone.unmount();
  const general = await renderPage({ path: "/settings/general" });
  await settle();
  expect(general.container.querySelector('[data-row-key="updates.channel"]')).toBeNull();
  expect(card(general.container)).toBeNull();
  general.unmount();
});

test("one track per channel, the followed one marked, the installed build saying You Are Here", async () => {
  const page = await renderChannels(null);
  await settle();
  const element = card(page.container)!;
  const tracks = [...element.querySelectorAll<HTMLElement>("[data-channel]")].map((node) => node.dataset.channel);
  expect(tracks).toEqual(["stable", "nightly", "canary", "dev"]);
  const nightly = element.querySelector<HTMLElement>('[data-channel="nightly"]')!;
  expect(nightly.querySelector("[data-channel-followed]")?.textContent).toBe("Following");
  expect(element.querySelectorAll("[data-channel-followed]").length).toBe(1);
  const here = [...nightly.querySelectorAll<HTMLElement>("[data-channel-build]")].filter((row) =>
    row.querySelector("[data-channel-here]"),
  );
  expect(here.map((row) => row.dataset.channelBuild)).toEqual(["3419"]);
  expect(element.querySelector('[data-channel="stable"]')?.textContent).toContain("No builds on this channel yet.");
  page.unmount();
});

test("choosing another channel in the row above moves Following to it at once", async () => {
  const page = await renderChannels(null);
  await settle();
  await run(() => page.store.set("updates.channel", "canary"));
  const followed = [...card(page.container)!.querySelectorAll("[data-channel-followed]")];
  expect(followed.map((node) => node.closest<HTMLElement>("[data-channel]")?.dataset.channel)).toEqual(["canary"]);
  page.unmount();
});

test("each build shows its health and pull reason and links to its commit, PRs and the changes since yours", async () => {
  const page = await renderChannels(null);
  await settle();
  const element = card(page.container)!;
  const pulled = element.querySelector<HTMLElement>('[data-channel-build="3421"]')!;
  expect(pulled.dataset.health).toBe("pulled");
  expect(pulled.textContent).toContain("Crashes on launch");
  expect(pulled.querySelector<HTMLAnchorElement>("[data-channel-compare]")?.href).toBe(
    "https://github.com/manaflow-ai/cmux/compare/3c1d9e0a...9f1e2d3c",
  );
  // Which PRs went into the build: the host's count, which opens every one as "#N title".
  const toggle = pulled.querySelector<HTMLButtonElement>("[data-channel-prs-toggle]")!;
  expect(toggle.textContent).toBe("PRs (3)");
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  expect(pulled.querySelector("[data-channel-pr]")).toBeNull();
  await run(() => toggle.click());
  expect(toggle.getAttribute("aria-expanded")).toBe("true");
  const prs = [...pulled.querySelectorAll<HTMLAnchorElement>("[data-channel-pr]")];
  expect(prs.map((pr) => pr.href)).toEqual([
    "https://github.com/manaflow-ai/cmux/pull/23947",
    "https://github.com/manaflow-ai/cmux/pull/23948",
    "https://github.com/manaflow-ai/cmux/pull/23949",
  ]);
  expect(pulled.querySelector("[data-channel-prs] li")?.textContent).toBe("#23947 Fix the Dock badge after a restart");
  // Other builds stay closed.
  expect(element.querySelectorAll("[data-channel-prs]").length).toBe(1);
  // The installed build compares with nothing.
  expect(element.querySelector('[data-channel-build="3419"] [data-channel-compare]')).toBeNull();
  expect(element.querySelector('[data-channel-build="3418"]')?.textContent).toContain("Kept on This Mac");
  page.unmount();
});

test("a build with no canary verdict has no badge; a rated one keeps its badge", async () => {
  const page = await renderChannels(null);
  await settle();
  const element = card(page.container)!;
  const unrated = element.querySelector<HTMLElement>('[data-channel-build="3422"]')!;
  expect(unrated.dataset.health).toBe("pending");
  expect(unrated.querySelector(".row-control .badge")).toBeNull();
  expect(unrated.textContent).not.toContain("Awaiting Verdict");
  expect(element.querySelector('[data-channel-build="3420"] .badge-warning')?.textContent).toBe("Held");
  page.unmount();
});

test("picking Nightly on a Dev build Nightly has not reached offers Go Back into the kept Nightly build", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channelSwitch = mockGoBack;
    },
  });
  await settle();
  await run(() => page.store.set("updates.channel", "dev"));
  await settle();
  expect(card(page.container)?.querySelector("[data-channel-switch]")).toBeNull();
  await run(() => page.store.set("updates.channel", "nightly"));
  await settle();
  const way = card(page.container)!.querySelector<HTMLElement>('[data-channel-switch="nightly"]')!;
  expect(way.textContent).toContain("Restarts once into 1.0.0-nightly.3418, kept on this Mac.");
  const button = way.querySelector<HTMLButtonElement>("[data-channel-go-back]")!;
  expect(button.textContent).toBe("Go Back to Nightly");
  await run(() => button.click());
  await settle();
  expect(page.provider.wentBack).toBe("3418");
  // A reply that carries another channel's way back (a read for an earlier pick) offers no button.
  await run(() => page.store.set("updates.channel", "dev"));
  await settle();
  expect(card(page.container)!.querySelector("[data-channel-go-back]")).toBeNull();
  page.unmount();
});

test("every build but the installed and pulled ones has Switch, which asks the host for that build", async () => {
  const page = await renderChannels(null);
  await settle();
  const dev = card(page.container)!.querySelector<HTMLElement>('[data-channel="dev"]')!;
  const switches = [...dev.querySelectorAll<HTMLButtonElement>("[data-channel-switch-build]")];
  // Newer (3422, 3420) and older (3418, kept) alike; never 3421 (pulled) or 3419 (You Are Here).
  expect(switches.map((button) => button.dataset.channelSwitchBuild)).toEqual(["3422", "3420", "3418"]);
  expect(switches.every((button) => button.textContent === "Switch")).toBe(true);
  await run(() => switches[2]!.click());
  await settle();
  expect(page.provider.switchedTo).toBe("3418");
  page.unmount();
});

test("a host's refusal of a Switch shows on that build's row", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.switchRefusal = "That build is no longer offered for download.";
    },
  });
  await settle();
  const row = card(page.container)!.querySelector<HTMLElement>('[data-channel="dev"] [data-channel-build="3422"]')!;
  await run(() => row.querySelector<HTMLButtonElement>("[data-channel-switch-build]")!.click());
  await settle();
  expect(row.querySelector(".row-error")?.textContent).toBe("That build is no longer offered for download.");
  page.unmount();
});

test("an older host sends no switch flags: no build offers Switch", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = {
        ...mockChannels,
        tracks: mockChannels.tracks.map((track) => ({
          ...track,
          builds: track.builds.map(({ switch: _, ...build }) => build),
        })),
      };
    },
  });
  await settle();
  expect(card(page.container)!.querySelector("[data-channel-switch-build]")).toBeNull();
  page.unmount();
});

test("a host with no updater shows no Channels card", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = null;
    },
  });
  await settle();
  expect(card(page.container)).toBeNull();
  expect(mockChannels.tracks.length).toBe(4);
  page.unmount();
});

test("the card names the app's acpmux daemon's build and whether it is up to date, as the host says", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, daemon: { title: "acpmux daemon", value: "abc123 (restarting…)" } };
    },
  });
  await settle();
  const row = card(page.container)!.querySelector<HTMLElement>("[data-channel-daemon]")!;
  expect(row.textContent).toContain("acpmux daemon");
  expect(row.textContent).toContain("abc123 (restarting…)");
  page.unmount();
  // A host without a local daemon sends none, and the card has no such row.
  const none = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, daemon: null };
    },
  });
  await settle();
  expect(card(none.container)!.querySelector("[data-channel-daemon]")).toBeNull();
  none.unmount();
});

test("the card lists the machines that cannot update in place or failed to, in one row, as the host says", async () => {
  const lines = [
    "lofty-lemon-stoat runs a cmux too old to update in place. Its chats and terminals keep working; features newer than its cmux stay off there.",
    "Couldn't update build-box: Bootstrap failed: 125",
  ];
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, machines: { title: "Other machines", lines } };
    },
  });
  await settle();
  const rows = card(page.container)!.querySelectorAll<HTMLElement>("[data-channel-machines]");
  expect(rows.length).toBe(1);
  expect(rows[0]!.textContent).toContain("Other machines");
  expect([...rows[0]!.querySelectorAll("[data-channel-machine]")].map((line) => line.textContent)).toEqual(lines);
  page.unmount();
  // None to list: no row.
  const none = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, machines: null };
    },
  });
  await settle();
  expect(card(none.container)!.querySelector("[data-channel-machines]")).toBeNull();
  none.unmount();
});

test("a machine failing while the card shows joins its row at once, without a re-read", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, machines: null };
    },
  });
  await settle();
  expect(card(page.container)!.querySelector("[data-channel-machines]")).toBeNull();
  const line = "Couldn't update build-box: Bootstrap failed: 125";
  await run(() => page.provider.setMachines({ title: "Other machines", lines: [line] }));
  const lines = [...card(page.container)!.querySelectorAll("[data-channel-machine]")].map((node) => node.textContent);
  expect(lines).toEqual([line]);
  await run(() => page.provider.setMachines(null));
  expect(card(page.container)!.querySelector("[data-channel-machines]")).toBeNull();
  page.unmount();
});

test("a machine too old to update in place has one Update button, which asks the host for that machine", async () => {
  const tooOld =
    "tidy-yellow-tern runs a cmux too old to update in place. Its chats and terminals keep working; features newer than its cmux stay off there.";
  const failed = "Couldn't update build-box: Bootstrap failed: 125";
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = {
        ...mockChannels,
        machines: {
          title: "Other machines",
          lines: [tooOld, failed],
          updates: ["cloud:vm-9c96", null],
          updateLabel: "Update",
        },
      };
    },
  });
  await settle();
  const buttons = [...card(page.container)!.querySelectorAll<HTMLButtonElement>("[data-channel-update-machine]")];
  expect(buttons.map((button) => [button.dataset.channelUpdateMachine, button.textContent])).toEqual([
    ["cloud:vm-9c96", "Update"],
  ]);
  await run(() => buttons[0]!.click());
  await settle();
  expect(page.provider.updatedMachines).toEqual(["cloud:vm-9c96"]);
  // The app's push: the machine is updating, so its line says so and has no button.
  const updating = "Updating tidy-yellow-tern to this Mac's build…";
  await run(() =>
    page.provider.setMachines({
      title: "Other machines",
      lines: [updating, failed],
      updates: [null, null],
      updateLabel: "Update",
    }),
  );
  expect([...card(page.container)!.querySelectorAll("[data-channel-machine]")].map((node) => node.textContent)).toEqual(
    [updating, failed],
  );
  expect(card(page.container)!.querySelector("[data-channel-update-machine]")).toBeNull();
  page.unmount();
});

test("an app that offers no Update button shows the lines only", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = {
        ...mockChannels,
        machines: { title: "Other machines", lines: ["Couldn't update build-box: disk full"] },
      };
    },
  });
  await settle();
  expect(card(page.container)!.querySelectorAll("[data-channel-machine]").length).toBe(1);
  expect(card(page.container)!.querySelector("[data-channel-update-machine]")).toBeNull();
  page.unmount();
});

test("Install an Earlier Nightly… opens the page at ?focus=channels[:N], which scrolls to the card", async () => {
  const scrolled: string[] = [];
  const view = globalThis.window.HTMLElement.prototype;
  const original = view.scrollIntoView;
  view.scrollIntoView = function (this: HTMLElement) {
    scrolled.push(this.dataset.card ?? this.tagName);
  };
  try {
    const page = await renderChannels("channels");
    await settle();
    expect(card(page.container)).not.toBeNull();
    expect(scrolled).toContain("channels");
    page.unmount();
    scrolled.length = 0;
    const again = await renderChannels("channels:2");
    await settle();
    expect(scrolled).toContain("channels");
    again.unmount();
    scrolled.length = 0;
    const plain = await renderChannels(null);
    await settle();
    expect(scrolled).not.toContain("channels");
    plain.unmount();
  } finally {
    view.scrollIntoView = original;
  }
});

test("a switch's stages show on its row with a bar, every other button waits, and null clears it", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channelSwitch = mockGoBack;
    },
  });
  await settle();
  await run(() => page.store.set("updates.channel", "nightly"));
  await settle();
  const element = card(page.container)!;
  const row = element.querySelector<HTMLElement>('[data-channel="nightly"] [data-channel-build="3422"]')!;
  // A Switch waits in a disabled fieldset (ChannelsCard's SwitchWaits), which `disabled` on a button
  // does not reflect.
  const enabled = () =>
    [...element.querySelectorAll<HTMLButtonElement>("[data-channel-switch-build], [data-channel-go-back]")].filter(
      (button) => !button.matches(":disabled"),
    );
  expect(enabled().length).toBeGreaterThan(1);
  await run(() => page.provider.setSwitchProgress({ build: "3422", label: "Downloading… 42%", fraction: 0.42 }));
  const button = row.querySelector<HTMLButtonElement>("[data-channel-switch-build]")!;
  expect(row.dataset.running).toBe("");
  expect(button.dataset.busy).toBe("");
  expect(button.textContent).toBe("Downloading… 42%");
  expect(row.querySelector<HTMLElement>("[data-channel-progress]")?.dataset.channelProgress).toBe("42");
  // Only the followed track's row shows it, though Dev lists the same build; every button waits.
  expect(element.querySelectorAll("[data-running]").length).toBe(1);
  expect(element.querySelectorAll("[data-channel-progress]").length).toBe(1);
  expect(enabled()).toEqual([]);
  // The checks: no share, so the bar sweeps.
  await run(() => page.provider.setSwitchProgress({ build: "3422", label: "Checking the download…", fraction: null }));
  expect(button.textContent).toBe("Checking the download…");
  expect(row.querySelector<HTMLElement>("[data-channel-progress]")?.dataset.channelProgress).toBe("indeterminate");
  await run(() => page.provider.setSwitchProgress(null));
  expect(element.querySelector("[data-running]")).toBeNull();
  expect(element.querySelector("[data-channel-progress]")).toBeNull();
  expect(button.textContent).toBe("Switch");
  expect(enabled().length).toBeGreaterThan(1);
  page.unmount();
});

test("a Go Back's stages show on the way back's row, not the kept build's Switch", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channelSwitch = mockGoBack;
    },
  });
  await settle();
  await run(() => page.store.set("updates.channel", "nightly"));
  await settle();
  const element = card(page.container)!;
  await run(() => page.provider.setSwitchProgress({ build: "3418", label: "Restarting…", fraction: null }));
  const way = element.querySelector<HTMLElement>('[data-channel-switch="nightly"]')!;
  expect(way.querySelector("[data-channel-go-back]")?.textContent).toBe("Restarting…");
  expect(way.querySelector("[data-channel-progress]")).not.toBeNull();
  expect(element.querySelectorAll("[data-running]").length).toBe(1);
  page.unmount();
});

test("a card opened mid-switch shows the read's progress", async () => {
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.channels = { ...mockChannels, progress: { build: "3420", label: "Restarting…", fraction: null } };
    },
  });
  await settle();
  const element = card(page.container)!;
  const running = [...element.querySelectorAll<HTMLElement>("[data-running]")];
  expect(running.map((row) => row.dataset.channelBuild)).toEqual(["3420"]);
  expect(running[0]!.closest<HTMLElement>("[data-channel]")?.dataset.channel).toBe("nightly");
  expect(running[0]!.querySelector("[data-channel-switch-build]")?.textContent).toBe("Restarting…");
  expect(
    [...element.querySelectorAll<HTMLButtonElement>("[data-channel-switch-build]")].every((button) =>
      button.matches(":disabled"),
    ),
  ).toBe(true);
  page.unmount();
});

test("a click shows busy at once, on the clicked row, before the host's first stage", async () => {
  let release!: () => void;
  const page = await renderChannels(null, {
    setup: (provider) => {
      provider.switchHold = new Promise<void>((resolve) => (release = resolve));
      provider.switchRefusal = "The download failed its signature check.";
    },
  });
  await settle();
  const element = card(page.container)!;
  // Dev's copy of the build, though Nightly (followed) lists it too: the clicked one shows it.
  const row = element.querySelector<HTMLElement>('[data-channel="dev"] [data-channel-build="3422"]')!;
  const button = row.querySelector<HTMLButtonElement>("[data-channel-switch-build]")!;
  await run(() => button.click());
  expect(row.dataset.running).toBe("");
  expect(button.dataset.busy).toBe("");
  expect(button.querySelector(".cv-spinner")).not.toBeNull();
  expect(button.textContent).toBe("Switch");
  expect(
    [...element.querySelectorAll<HTMLButtonElement>("[data-channel-switch-build]")].every((other) =>
      other.matches(":disabled"),
    ),
  ).toBe(true);
  await run(() => page.provider.setSwitchProgress({ build: "3422", label: "Downloading… 7%", fraction: 0.07 }));
  expect(button.textContent).toBe("Downloading… 7%");
  expect(element.querySelectorAll("[data-running]").length).toBe(1);
  // The host refuses: its stages end and its reason shows in that row; every button is back.
  await run(() => page.provider.setSwitchProgress(null));
  await run(() => release());
  await settle();
  expect(row.dataset.running).toBeUndefined();
  expect(row.querySelector(".row-error")?.textContent).toBe("The download failed its signature check.");
  expect(button.matches(":disabled")).toBe(false);
  page.unmount();
});
