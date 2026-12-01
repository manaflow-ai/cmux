import { makeSecretProviderDefinitionRegistry } from "@cmux-engine/secret-provider-core/shared/definition";
import * as OnePassword from "@cmux-engine/secret-provider-onepassword/shared/definition";

export const builtInSecretProviderDefinitions = makeSecretProviderDefinitionRegistry([
  OnePassword.definition,
]);
