//! The effectful resource topology operation path: idempotent effects that create, close or reshape topology.

use super::*;

impl Mux {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn resource_effectful_topology_operation(
        self: &Arc<Self>,
        operation: ResourceOperation,
        selectors: ResourceSelectors,
        fields: Map<String, Value>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
        fingerprint: &Value,
    ) -> anyhow::Result<ResourcePatchCommit> {
        if is_created_path_operation(operation) {
            return self.resource_correlated_creation_operation(
                operation,
                vec![selectors],
                fields,
                expected_revision,
                mutation,
                fingerprint,
            );
        }
        let _creation_handoff = is_resource_close_operation(operation)
            .then(|| self.resource_creation_handoff.write().unwrap());
        let _creation_fence = is_resource_close_operation(operation)
            .then(|| self.resource_creation_execution.lock().unwrap());
        let operation_name = operation_name(operation);
        let preparation = {
            let mut registry = self.workspace_registry.lock().unwrap();
            if let Some(preparation) =
                registry.lookup_resource_effect(&mutation.id, &operation_name, fingerprint)?
            {
                preparation
            } else {
                let mut state = self.lock_state_pinned(&registry).unwrap();
                let intent = self.resource_topology_effect_intent(
                    operation,
                    &selectors,
                    &fields,
                    ResourceEffectIntentContext { expected_revision, mutation },
                    &mut state,
                    &registry,
                )?;
                registry.prepare_resource_effect_for(
                    mutation,
                    &operation_name,
                    fingerprint,
                    &intent,
                    None,
                    expected_revision,
                )?
            }
        };
        match preparation {
            ResourceEffectPreparation::Committed { outcome, revision } => match outcome {
                ResourceEffectOutcome::Success(result) => {
                    Ok(ResourcePatchCommit { revision, result, replayed: true })
                }
                ResourceEffectOutcome::Failure(error) => Err(anyhow::Error::new(error)),
            },
            ResourceEffectPreparation::Indeterminate => {
                self.report_resource_effect_indeterminate(
                    &mutation.id,
                    &operation_name,
                    crate::resource_api::EARLIER_ATTEMPT_CAUSE,
                );
                Err(anyhow::Error::new(resource_effect_indeterminate(
                    &mutation.id,
                    &operation_name,
                )))
            }
            ResourceEffectPreparation::Execute { .. } => {
                let intent = self.mark_resource_effect_executing(
                    &mutation.id,
                    &operation_name,
                    fingerprint,
                )?;
                if is_resource_close_operation(operation) {
                    let committed = match self.commit_resource_close_effect(
                        operation,
                        &intent,
                        &mutation.id,
                        &operation_name,
                        fingerprint,
                        &mutation.actor,
                    ) {
                        Ok(committed) => committed,
                        Err(error) => {
                            // A refused close (home, pinned column, live chat tab) is a typed, committed failure.
                            let error = error
                                .downcast_ref::<ResourceError>()
                                .cloned()
                                .or_else(|| crate::state::home_store::resource_error(&error))
                                .unwrap_or_else(|| {
                                    ResourceError::operation_failed(
                                        &operation_name,
                                        format!("{error:#}"),
                                        json!({"idempotency_key":mutation.id}),
                                    )
                                });
                            return Err(self.commit_topology_failure_or_indeterminate(
                                &mutation.id,
                                &operation_name,
                                fingerprint,
                                error,
                            ));
                        }
                    };
                    drop(_creation_fence);
                    drop(_creation_handoff);
                    return Ok(self.finish_resource_close(committed));
                }
                #[cfg(test)]
                if let Some(hook) = self
                    .topology_effect_before_execute
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .clone()
                {
                    hook();
                }
                let result = match self.execute_resource_topology_effect(
                    &mutation.actor,
                    operation,
                    &intent,
                ) {
                    Ok(result) => result,
                    Err(error)
                        if error.downcast_ref::<ResourceError>().is_some_and(|error| {
                            error.code == "confirmation.required"
                                || error.code == crate::request_origin::ORIGIN_FORBIDDEN
                        }) || crate::state::home_store::resource_error(&error).is_some() =>
                    {
                        let error = crate::state::home_store::resource_error(&error)
                            .or_else(|| error.downcast_ref::<ResourceError>().cloned())
                            .expect("checked");
                        return Err(self.commit_topology_failure_or_indeterminate(
                            &mutation.id,
                            &operation_name,
                            fingerprint,
                            error,
                        ));
                    }
                    Err(error)
                        if operation == ResourceOperation::ScreenLayoutUndo
                            && error.downcast_ref::<LayoutUndoError>().is_some() =>
                    {
                        // A stale undo is rejected before it changes live or durable state.
                        // Preserve that deterministic race as a committed revision conflict
                        // instead of poisoning the idempotency key as indeterminate.
                        let Some(expected) = expected_revision else {
                            let error = ResourceError::operation_failed(
                                &operation_name,
                                format!("{error:#}"),
                                json!({"idempotency_key":mutation.id}),
                            );
                            return Err(self.commit_topology_failure_or_indeterminate(
                                &mutation.id,
                                &operation_name,
                                fingerprint,
                                error,
                            ));
                        };
                        // The read is its own statement: its registry guard ends here,
                        // before an Err arm that marks the effect indeterminate (and so
                        // locks the registry again).
                        let snapshot = self
                            .workspace_registry
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .resource_topology_snapshot();
                        let actual = match snapshot {
                            Ok(snapshot) => snapshot.revision,
                            Err(error) => {
                                return Err(self.indeterminate_topology_effect(
                                    &mutation.id,
                                    &operation_name,
                                    &format!("the topology revision could not be read: {error:#}"),
                                ));
                            }
                        };
                        let error = ResourceError::revision_conflict(expected, actual);
                        return Err(self.commit_topology_failure_or_indeterminate(
                            &mutation.id,
                            &operation_name,
                            fingerprint,
                            error,
                        ));
                    }
                    Err(error) => {
                        return Err(self.indeterminate_topology_effect(
                            &mutation.id,
                            &operation_name,
                            &format!("the effect failed: {error:#}"),
                        ));
                    }
                };
                match self.commit_full_resource_effect_projection(
                    &mutation.id,
                    &operation_name,
                    fingerprint,
                    result,
                ) {
                    Ok(commit) => Ok(commit),
                    Err(error) => Err(self.indeterminate_topology_effect(
                        &mutation.id,
                        &operation_name,
                        &format!("the outcome commit failed: {error:#}"),
                    )),
                }
            }
        }
    }

    /// Commits `error` as the effect's failed outcome. When that commit
    /// fails, the effect is indeterminate, and the daemon log gets both the
    /// failure and the commit error.
    fn commit_topology_failure_or_indeterminate(
        &self,
        idempotency_key: &str,
        operation: &str,
        fingerprint: &Value,
        error: ResourceError,
    ) -> anyhow::Error {
        match self.commit_resource_effect(
            idempotency_key,
            operation,
            fingerprint,
            &ResourceEffectOutcome::Failure(error.clone()),
            None,
        ) {
            Ok(_) => anyhow::Error::new(error),
            Err(commit_error) => self.indeterminate_topology_effect(
                idempotency_key,
                operation,
                &format!(
                    "the effect failed ({}: {}) and its failure outcome commit failed: {commit_error:#}",
                    error.code, error.message
                ),
            ),
        }
    }

    /// Marks a topology effect indeterminate and logs `cause`, so the daemon
    /// log says why the response is `mutation.indeterminate`.
    fn indeterminate_topology_effect(
        &self,
        idempotency_key: &str,
        operation: &str,
        cause: &str,
    ) -> anyhow::Error {
        self.report_resource_effect_indeterminate(idempotency_key, operation, cause);
        let _ = self.mark_resource_effect_indeterminate(idempotency_key);
        anyhow::Error::new(resource_effect_indeterminate(idempotency_key, operation))
    }
}
