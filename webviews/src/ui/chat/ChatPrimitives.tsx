// Composable presentational chat primitives inspired by shadcn ai-elements/base/chat
// (Message, Bubble, Marker, Trace) built on @base-ui/react and cmux design tokens.
// Zero scroll side effects, zero ResizeObservers, zero private material overrides.
import type { HTMLAttributes, ReactNode } from "react";
import { Collapsible } from "@base-ui/react/collapsible";
import { cx } from "../cx";

export type MessageAlign = "start" | "end";

export function Message({
  align = "start",
  className,
  children,
  ...rest
}: HTMLAttributes<HTMLDivElement> & { align?: MessageAlign }) {
  return (
    <div className={cx("ui-chat-message", className)} data-align={align} {...rest}>
      {children}
    </div>
  );
}

export function MessageAvatar({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-chat-message-avatar", className)} {...rest}>
      {children}
    </div>
  );
}

export function MessageHeader({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-chat-message-header", className)} {...rest}>
      {children}
    </div>
  );
}

export function MessageContent({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-chat-message-content", className)} {...rest}>
      {children}
    </div>
  );
}

export function MessageFooter({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-chat-message-footer", className)} {...rest}>
      {children}
    </div>
  );
}

export type BubbleVariant = "default" | "secondary" | "muted" | "ghost" | "destructive";

export function Bubble({
  variant = "default",
  align = "start",
  className,
  children,
  ...rest
}: HTMLAttributes<HTMLDivElement> & { variant?: BubbleVariant; align?: MessageAlign }) {
  return (
    <div className={cx("ui-chat-bubble", className)} data-variant={variant} data-align={align} {...rest}>
      {children}
    </div>
  );
}

export function BubbleContent({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-chat-bubble-content", className)} {...rest}>
      {children}
    </div>
  );
}

export type MarkerVariant = "default" | "border" | "separator";

export function Marker({
  variant = "separator",
  className,
  children,
  ...rest
}: HTMLAttributes<HTMLDivElement> & { variant?: MarkerVariant }) {
  return (
    <div className={cx("ui-chat-marker", className)} data-variant={variant} {...rest}>
      {children}
    </div>
  );
}

export function MarkerIcon({ className, children, ...rest }: HTMLAttributes<HTMLSpanElement>) {
  return (
    <span aria-hidden="true" className={cx("ui-chat-marker-icon", className)} {...rest}>
      {children}
    </span>
  );
}

export function MarkerContent({ className, children, ...rest }: HTMLAttributes<HTMLSpanElement>) {
  return (
    <span className={cx("ui-chat-marker-content", className)} {...rest}>
      {children}
    </span>
  );
}

export type TraceProps = {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  trigger: ReactNode;
  children: ReactNode;
  className?: string;
};

export function Trace({ open, onOpenChange, trigger, children, className }: TraceProps) {
  return (
    <Collapsible.Root open={open} onOpenChange={onOpenChange} className={cx("ui-chat-trace", className)}>
      <Collapsible.Trigger className="ui-chat-trace-trigger">{trigger}</Collapsible.Trigger>
      <Collapsible.Panel className="ui-chat-trace-panel">{children}</Collapsible.Panel>
    </Collapsible.Root>
  );
}
