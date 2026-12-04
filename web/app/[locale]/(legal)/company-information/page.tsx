import type { Metadata } from "next";
import { companyContact } from "../../../lib/site-identity";
import { legalMetadata } from "../legal-metadata";

// The Organization JSON-LD with this entity, address and contact is in the
// root layout (app/lib/site-identity.ts), so every page carries the same one.
const {
  legalName,
  email: contactEmail,
  streetAddress,
  addressLocality: locality,
  addressRegion: region,
  postalCode,
} = companyContact;

export const metadata: Metadata = {
  ...legalMetadata(
    "/company-information",
    "Company information — cmux",
    "Legal entity, address, contact, and domain information for cmux and Manaflow",
  ),
  robots: {
    index: false,
    follow: false,
  },
};

export default function CompanyInformationPage() {
  return (
    <>
      <h1>Company information</h1>
      <p>
        This page provides the official legal entity and domain information for
        cmux.
      </p>

      <dl className="my-8 grid max-w-3xl gap-0 overflow-hidden rounded-lg border border-border">
        <CompanyDetail term="Legal entity">{legalName}</CompanyDetail>
        <CompanyDetail term="Business address">
          <address className="not-italic">
            {streetAddress}
            <br />
            {locality}, {region} {postalCode}
            <br />
            United States
          </address>
        </CompanyDetail>
        <CompanyDetail term="Contact">
          <a href={`mailto:${contactEmail}`}>{contactEmail}</a>
        </CompanyDetail>
        <CompanyDetail term="Company domain">
          <a href="https://manaflow.com">manaflow.com</a>
        </CompanyDetail>
        <CompanyDetail term="Product domain">
          <a href="https://cmux.com">cmux.com</a>
        </CompanyDetail>
      </dl>

      <h2>Domain ownership and operation</h2>
      <p>
        {legalName} owns and operates <a href="https://manaflow.com">manaflow.com</a>{" "}
        and <a href="https://cmux.com">cmux.com</a>. cmux is developed and
        operated by {legalName}.
      </p>
      <p>Last updated: July 30, 2026</p>
    </>
  );
}

function CompanyDetail({
  term,
  children,
}: {
  readonly term: string;
  readonly children: React.ReactNode;
}) {
  return (
    <div className="grid gap-1 border-b border-border px-5 py-4 last:border-b-0 sm:grid-cols-[11rem_1fr] sm:gap-6">
      <dt className="font-medium">{term}</dt>
      <dd>{children}</dd>
    </div>
  );
}
