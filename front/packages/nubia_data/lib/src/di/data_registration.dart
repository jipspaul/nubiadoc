import 'package:get_it/get_it.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../cache/appointments_cache.dart';
import '../cache/drift/drift_appointments_cache.dart';
import '../cache/drift/nubia_database.dart';
import '../remote/account/account_api.dart';
import '../remote/appointment_motifs/appointment_motifs_api.dart';
import '../remote/auth/auth_api.dart';
import '../remote/billing/billing_api.dart';
import '../remote/cabinet_correspondents/cabinet_correspondents_api.dart';
import '../remote/cabinet_info/cabinet_info_api.dart';
import '../remote/cabinet_info/cabinet_act_categories_api.dart';
import '../remote/medical_record/medical_record_api.dart';
import '../remote/cabinet_agenda/cabinet_agenda_api.dart';
import '../remote/cabinet_appointments/cabinet_appointments_api.dart';
import '../remote/cabinet_dashboard/cabinet_dashboard_api.dart';
import '../remote/cabinet_messaging/cabinet_messaging_api.dart';
import '../remote/cabinet_patients/cabinet_patients_api.dart';
import '../remote/patient_tags/patient_tags_api.dart';
import '../remote/patient_alerts/patient_alerts_api.dart';
import '../remote/patient_documents/patient_documents_api.dart';
import '../remote/orthodontics/orthodontics_api.dart';
import '../remote/sterilization/sterilization_api.dart';
import '../remote/cabinet_vcard/cabinet_vcard_api.dart';
import '../remote/stock_items/stock_items_api.dart';
import '../remote/stock_locations/stock_locations_api.dart';
import '../remote/stock_import/stock_import_api.dart';
import '../remote/data_import/data_import_api.dart';
import '../remote/lab_work_orders/lab_work_orders_api.dart';
import '../remote/cabinet_tasks/cabinet_tasks_api.dart';
import '../remote/maintenance/maintenance_api.dart';
import '../remote/cabinet_briefs/cabinet_briefs_api.dart';
import '../remote/leave_requests/leave_requests_api.dart';
import '../remote/dental_chart/dental_chart_api.dart';
import '../remote/periodontal_chart/periodontal_chart_api.dart';
import '../remote/cabinet_medical_questionnaire/cabinet_medical_questionnaire_api.dart';
import '../remote/questionnaire_templates/questionnaire_template_api.dart';
import '../remote/treatment_plans/treatment_plans_api.dart';
import '../remote/treatment_sessions/treatment_sessions_api.dart';
import '../remote/cabinet_team_messages/cabinet_team_messages_api.dart';
import '../remote/cabinet_quotes/cabinet_quotes_api.dart';
import '../remote/invoice_reminder/invoice_reminder_api.dart';
import '../remote/quote_events/quote_events_api.dart';
import '../remote/quote_attachments/quote_attachments_api.dart';
import '../remote/quote_attestation/quote_attestation_api.dart';
import '../remote/quote_documents/patient_quote_documents_api.dart';
import '../remote/letter_templates/letter_templates_api.dart';
import '../remote/letters/letters_api.dart';
import '../remote/cabinet_payouts/cabinet_payouts_api.dart';
import '../remote/cabinet_stats/cabinet_stats_api.dart';
import '../remote/cabinet_opportunities/cabinet_opportunities_api.dart';
import '../remote/cash_collection/cash_collection_api.dart';
import '../remote/audit_log/audit_log_api.dart';
import '../remote/compliance/compliance_api.dart';
import '../remote/clinical/clinical_session_api.dart';
import '../remote/consultation/consultation_api.dart';
import '../remote/consent_templates/consent_template_api.dart';
import '../remote/cr_templates/cr_template_api.dart';
import '../remote/consultation_cr/consultation_cr_api.dart';
import '../remote/dashboard/dashboard_api.dart';
import '../remote/dashboard_layout/dashboard_layout_api.dart';
import '../remote/documents/document_api.dart';
import '../remote/patient_treatment_plans/patient_treatment_plans_api.dart';
import '../remote/implant_passport/implant_passport_api.dart';
import '../remote/members/members_api.dart';
import '../remote/cabinet_invite_links/cabinet_invite_links_api.dart';
import '../remote/provider_stamp/provider_stamp_api.dart';
import '../remote/messaging/messaging_api.dart';
import '../remote/notifications/notification_api.dart';
import '../remote/patient_pharmacy/patient_pharmacy_api.dart';
import '../remote/pharmacy_directory/pharmacy_directory_api.dart';
import '../remote/pharmacy_orders/pharmacy_orders_api.dart';
import '../remote/pharmacy_quotes/pharmacy_quotes_api.dart';
import '../remote/pharmacy_session/pharmacy_session_api.dart';
import '../remote/pharmacy_stock/pharmacy_stock_api.dart';
import '../remote/practitioner_kpis/practitioner_kpis_api.dart';
import '../remote/prescriptions/prescription_api.dart';
import '../remote/reviews/review_api.dart';
import '../remote/scheduling/scheduling_api.dart';
import '../remote/search/search_api.dart';
import '../remote/secretariat/secretariat_api.dart';
import '../remote/slots/slots_api.dart';
import '../remote/today_notes/today_notes_api.dart';
import '../remote/waiting_room/waiting_room_api.dart';
import '../repositories/account_repository_impl.dart';
import '../repositories/appointment_motifs_repository_impl.dart';
import '../repositories/search_repository_impl.dart';
import '../repositories/appointment_repository_impl.dart';
import '../repositories/auth_repository_impl.dart';
import '../repositories/billing_repository_impl.dart';
import '../repositories/cabinet_repository_impl.dart';
import '../repositories/cabinet_act_categories_repository_impl.dart';
import '../repositories/medical_record_repository_impl.dart';
import '../repositories/cabinet_agenda_repository_impl.dart';
import '../repositories/cabinet_appointments_repository_impl.dart';
import '../repositories/cabinet_correspondents_repository_impl.dart';
import '../repositories/cabinet_dashboard_repository_impl.dart';
import '../repositories/cabinet_message_repository_impl.dart';
import '../repositories/cabinet_patients_repository_impl.dart';
import '../repositories/patient_tags_repository_impl.dart';
import '../repositories/patient_alerts_repository_impl.dart';
import '../repositories/patient_documents_repository_impl.dart';
import '../repositories/implant_passport_repository_impl.dart';
import '../repositories/orthodontics_repository_impl.dart';
import '../repositories/sterilization_repository_impl.dart';
import '../repositories/cabinet_vcard_repository_impl.dart';
import '../repositories/stock_items_repository_impl.dart';
import '../repositories/stock_locations_repository_impl.dart';
import '../repositories/stock_import_repository_impl.dart';
import '../repositories/data_import_repository_impl.dart';
import '../repositories/lab_work_orders_repository_impl.dart';
import '../repositories/cabinet_tasks_repository_impl.dart';
import '../repositories/maintenance_repository_impl.dart';
import '../repositories/cabinet_briefs_repository_impl.dart';
import '../repositories/leave_requests_repository_impl.dart';
import '../repositories/dental_chart_repository_impl.dart';
import '../repositories/periodontal_chart_repository_impl.dart';
import '../repositories/cabinet_medical_questionnaire_repository_impl.dart';
import '../repositories/questionnaire_template_repository_impl.dart';
import '../repositories/treatment_plans_repository_impl.dart';
import '../repositories/treatment_sessions_repository_impl.dart';
import '../repositories/cabinet_team_messages_repository_impl.dart';
import '../repositories/cabinet_quotes_repository_impl.dart';
import '../repositories/invoice_reminder_repository_impl.dart';
import '../repositories/quote_events_repository_impl.dart';
import '../repositories/quote_attachments_repository_impl.dart';
import '../repositories/quote_attestation_repository_impl.dart';
import '../repositories/patient_quote_documents_repository_impl.dart';
import '../repositories/letter_templates_repository_impl.dart';
import '../repositories/letters_repository_impl.dart';
import '../repositories/medication_reference_repository_impl.dart';
import '../repositories/cabinet_payouts_repository_impl.dart';
import '../repositories/cabinet_stats_repository_impl.dart';
import '../repositories/cabinet_opportunities_repository_impl.dart';
import '../repositories/cash_collection_repository_impl.dart';
import '../repositories/audit_log_repository_impl.dart';
import '../repositories/compliance_repository_impl.dart';
import '../repositories/cached_appointments_repository_impl.dart';
import '../repositories/clinical_session_repository_impl.dart';
import '../repositories/consultation_repository_impl.dart';
import '../repositories/consent_template_repository_impl.dart';
import '../repositories/cr_template_repository_impl.dart';
import '../repositories/consultation_cr_repository_impl.dart';
import '../repositories/dashboard_repository_impl.dart';
import '../repositories/dashboard_layout_repository_impl.dart';
import '../repositories/document_repository_impl.dart';
import '../repositories/patient_treatment_plans_repository_impl.dart';
import '../repositories/members_repository_impl.dart';
import '../repositories/cabinet_invite_links_repository_impl.dart';
import '../repositories/provider_stamp_repository_impl.dart';
import '../repositories/message_repository_impl.dart';
import '../repositories/notification_repository_impl.dart';
import '../repositories/pro_notification_preferences_repository_impl.dart';
import '../repositories/patient_pharmacy_repository_impl.dart';
import '../repositories/pharmacy_directory_repository_impl.dart';
import '../repositories/pharmacy_orders_repository_impl.dart';
import '../repositories/pharmacy_quotes_repository_impl.dart';
import '../repositories/pharmacy_session_repository_impl.dart';
import '../repositories/practitioner_kpis_repository_impl.dart';
import '../repositories/prescription_repository_impl.dart';
import '../repositories/review_repository_impl.dart';
import '../repositories/secretariat_repository_impl.dart';
import '../repositories/slots_repository_impl.dart';
import '../repositories/today_notes_repository_impl.dart';
import '../repositories/stock_requests_repository_impl.dart';
import '../repositories/user_settings_repository_impl.dart';
import '../repositories/waiting_room_repository_impl.dart';
import '../realtime/polling_pharmacy_order_events.dart';
import '../realtime/ws_client.dart';
import '../realtime/ws_pharmacy_order_events.dart';
import '../realtime/ws_notification_events.dart';

/// Registers the data layer: Dio APIs, repository implementations and use cases.
///
/// Call after `registerCore(gi)` so that [ApiClient]/[TokenStorage] are
/// available. GetIt resolves each constructor argument by type via `gi()`.
///
/// [includeClinical] gates the clinical + prescription stacks. The secretariat
/// app passes `false`, guaranteeing no clinical repository/use case is ever
/// registered in its container (no code path to clinical data).
///
/// [includePro] gates the pro/cabinet data stack (9 APIs + repos for the
/// practitioner and secretariat surfaces). Pass `true` in the pro apps.
/// When `includePro == true` and `includeClinical == false`, the
/// [ConsultationApi]/[ConsultationRepository] are NOT registered (secretariat
/// binary does not access clinical data).
///
/// [useCache] enables the offline cache layer for appointments. When `true`,
/// [AppointmentRepository] is backed by [CachedAppointmentsRepositoryImpl]
/// wrapping the remote implementation via a Drift SQLite cache.
///
/// [includePharmacy] gates the pharmacy-tenant stack (app pharmacie : JWT
/// `kind:"pharma"`, /v1/pharmacy/*). Mutually exclusive with [includePro].
/// When `false`, the patient-side pharmacy stack (/v1/account/*) is
/// registered instead — the pharmacy-tenant repositories are never present
/// in the other apps' containers.
void registerData(
  GetIt gi, {
  bool includeClinical = true,
  bool includePro = false,
  bool includePharmacy = false,
  bool useCache = false,
}) {
  assert(
    !(includePro && includePharmacy),
    'includePro et includePharmacy sont mutuellement exclusifs',
  );
  // --- APIs (each takes ApiClient) -----------------------------------------
  gi
    ..registerLazySingleton<AccountApi>(() => AccountApi(gi()))
    ..registerLazySingleton<AuthApi>(() => AuthApi(gi()))
    ..registerLazySingleton<BillingApi>(() => BillingApi(gi()))
    ..registerLazySingleton<DashboardApi>(() => DashboardApi(gi()))
    ..registerLazySingleton<DashboardLayoutApi>(() => DashboardLayoutApi(gi()))
    ..registerLazySingleton<DocumentApi>(() => DocumentApi(gi()))
    ..registerLazySingleton<PatientTreatmentPlansApi>(
      () => PatientTreatmentPlansApi(gi()),
    )
    ..registerLazySingleton<ImplantPassportApi>(() => ImplantPassportApi(gi()))
    ..registerLazySingleton<MessagingApi>(() => MessagingApi(gi()))
    ..registerLazySingleton<NotificationApi>(() => NotificationApi(gi()))
    ..registerLazySingleton<ReviewApi>(() => ReviewApi(gi()))
    ..registerLazySingleton<SchedulingApi>(() => SchedulingApi(gi()))
    ..registerLazySingleton<SearchApi>(() => SearchApi(gi()))
    ..registerLazySingleton<PatientQuoteDocumentsApi>(
      () => PatientQuoteDocumentsApi(gi()),
    );

  // --- Repositories ---------------------------------------------------------
  if (useCache) {
    gi
      ..registerLazySingleton<NubiaDatabase>(NubiaDatabase.production)
      ..registerLazySingleton<AppointmentsCache>(
        () => DriftAppointmentsCache(gi()),
      );
  }

  gi
    ..registerLazySingleton<UserSettingsRepository>(
      () => InMemoryUserSettingsRepository(),
    )
    ..registerLazySingleton<AccountRepository>(
      () => AccountRepositoryImpl(gi()),
    )
    ..registerLazySingleton<AppointmentRepository>(
      () => useCache
          ? CachedAppointmentsRepositoryImpl(
              remote: AppointmentRepositoryImpl(gi()),
              cache: gi(),
            )
          : AppointmentRepositoryImpl(gi()),
    )
    ..registerLazySingleton<AuthRepository>(
      () => AuthRepositoryImpl(gi(), gi(), gi()),
    )
    ..registerLazySingleton<BillingRepository>(
      () => BillingRepositoryImpl(gi()),
    )
    ..registerLazySingleton<DashboardRepository>(
      () => DashboardRepositoryImpl(gi()),
    )
    ..registerLazySingleton<DashboardLayoutRepository>(
      () => DashboardLayoutRepositoryImpl(gi()),
    )
    ..registerLazySingleton<DocumentRepository>(
      () => DocumentRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PatientTreatmentPlansRepository>(
      () => PatientTreatmentPlansRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ImplantPassportRepository>(
      () => ImplantPassportRepositoryImpl(gi()),
    )
    ..registerLazySingleton<MessageRepository>(
      () => MessageRepositoryImpl(gi(), gi()),
    )
    ..registerLazySingleton<NotificationRepository>(
      () => NotificationRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ProNotificationPreferencesRepository>(
      () => ProNotificationPreferencesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ReviewRepository>(
      () => ReviewRepositoryImpl(gi()),
    )
    ..registerLazySingleton<SearchRepository>(
      () => SearchRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PatientQuoteDocumentsRepository>(
      () => PatientQuoteDocumentsRepositoryImpl(gi()),
    );

  // --- Annuaire pharmacie (toutes les apps) ---------------------------------
  gi
    ..registerLazySingleton<PharmacyDirectoryApi>(
      () => PharmacyDirectoryApi(gi()),
    )
    ..registerLazySingleton<PharmacyDirectoryRepository>(
      () => PharmacyDirectoryRepositoryImpl(gi()),
    )
    ..registerFactory(() => SearchPharmaciesUseCase(gi()))
    ..registerFactory(() => GetPatientPharmacyUseCase(gi()));

  // --- Notifications temps réel (canal WS `notifications`, toutes les apps) --
  gi.registerLazySingleton<NotificationEventsPort>(
    () => WsNotificationEvents(
      client: WsClient(
        baseWsUrl: _wsUrl(),
        accessTokenProvider: () => gi<TokenStorage>().getAccessToken(),
      ),
    ),
    dispose: (port) => port.dispose(),
  );

  // --- Use cases ------------------------------------------------------------
  _registerUseCases(gi);

  if (includeClinical) {
    _registerClinical(gi);
  }

  if (includePro) {
    _registerPro(gi, includeClinical: includeClinical);
  }

  if (includePharmacy) {
    _registerPharmacy(gi);
  } else {
    _registerPatientPharmacy(gi);
  }
}

/// Espace patient : pharmacie déclarée, commandes click-and-collect,
/// devis d'officine (/v1/account/*).
void _registerPatientPharmacy(GetIt gi) {
  gi
    ..registerLazySingleton<PatientPharmacyApi>(
      () => PatientPharmacyApi(gi()),
    )
    ..registerLazySingleton<PatientPharmacyRepository>(
      () => PatientPharmacyRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PharmacyQuotesApi>(
      () => PharmacyQuotesApi(gi(), space: PharmacyQuotesSpace.patient),
    )
    ..registerLazySingleton<PharmacyQuotesRepository>(
      () => PharmacyQuotesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PharmacyOrderEventsPort>(
      // WebSocket (lot F10) avec fallback polling — swap invisible pour
      // les blocs (même port).
      () => WsPharmacyOrderEvents(
        client: WsClient(
          baseWsUrl: _wsUrl(),
          accessTokenProvider: () => gi<TokenStorage>().getAccessToken(),
        ),
        accessTokenProvider: () => gi<TokenStorage>().getAccessToken(),
        fallback: PollingPharmacyOrderEvents(
          fetchOrder: (id) => gi<PatientPharmacyRepository>().getOrder(id),
        ),
        fetchOrder: (id) => gi<PatientPharmacyRepository>().getOrder(id),
      ),
      dispose: (port) => port.dispose(),
    )
    ..registerFactory(() => GetMyPharmacyUseCase(gi()))
    ..registerFactory(() => SetMyPharmacyUseCase(gi()))
    ..registerFactory(() => CreatePharmacyOrderUseCase(gi()))
    ..registerFactory(() => ListMyPrescriptionsUseCase(gi()))
    ..registerFactory(() => ListPatientPharmacyOrdersUseCase(gi()))
    ..registerFactory(() => GetPatientPharmacyOrderUseCase(gi()))
    ..registerFactory(() => CancelPharmacyOrderUseCase(gi()))
    ..registerFactory(() => GetPickupTokenUseCase(gi()))
    ..registerFactory(() => WatchPatientPharmacyOrderUseCase(gi()))
    ..registerFactory(() => ListPharmacyQuotesUseCase(gi()))
    ..registerFactory(() => DecidePharmacyQuoteUseCase(gi()));
}

/// Espace pharmacie (tenant dédié, JWT kind="pharma") : commandes, stock,
/// devis, messagerie (mêmes formes JSON que /v1/cabinet/* via basePath).
void _registerPharmacy(GetIt gi) {
  gi
    ..registerLazySingleton<PharmacySessionApi>(
      () => PharmacySessionApi(gi()),
    )
    ..registerLazySingleton<PharmacySessionRepositoryImpl>(
      () => PharmacySessionRepositoryImpl(gi(), gi()),
    )
    ..registerLazySingleton<PharmacySessionRepository>(
      () => gi<PharmacySessionRepositoryImpl>(),
    )
    ..registerFactory(() => GetPharmacyMembershipsUseCase(gi()))
    ..registerFactory(() => SelectPharmacyContextUseCase(gi()))
    ..registerLazySingleton<PharmacyOrdersApi>(
      () => PharmacyOrdersApi(gi()),
    )
    ..registerLazySingleton<PharmacyOrdersRepository>(
      () => PharmacyOrdersRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PharmacyStockApi>(
      () => PharmacyStockApi(gi()),
    )
    ..registerLazySingleton<StockRequestsRepository>(
      () => StockRequestsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PharmacyQuotesApi>(
      () => PharmacyQuotesApi(gi()),
    )
    ..registerLazySingleton<PharmacyQuotesRepository>(
      () => PharmacyQuotesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetMessagingApi>(
      () => CabinetMessagingApi(gi(), basePath: '/pharmacy'),
    )
    ..registerLazySingleton<CabinetMessageRepository>(
      () => CabinetMessageRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PharmacyOrderEventsPort>(
      // WebSocket (lot F10) avec fallback polling — swap invisible pour
      // les blocs (même port).
      () => WsPharmacyOrderEvents(
        client: WsClient(
          baseWsUrl: _wsUrl(),
          accessTokenProvider: () => gi<TokenStorage>().getAccessToken(),
        ),
        accessTokenProvider: () => gi<TokenStorage>().getAccessToken(),
        fallback: PollingPharmacyOrderEvents(
          fetchOrders: () => gi<PharmacyOrdersRepository>().list(),
        ),
        fetchOrders: () => gi<PharmacyOrdersRepository>().list(),
      ),
      dispose: (port) => port.dispose(),
    )
    ..registerFactory(() => ListPharmacyOrdersUseCase(gi()))
    ..registerFactory(() => GetPharmacyOrderUseCase(gi()))
    ..registerFactory(() => AcceptPharmacyOrderUseCase(gi()))
    ..registerFactory(() => MarkPharmacyOrderReadyUseCase(gi()))
    ..registerFactory(() => RejectPharmacyOrderUseCase(gi()))
    ..registerFactory(() => ConfirmPharmacyPickupUseCase(gi()))
    ..registerFactory(() => GetPharmacyOrderPrescriptionUrlUseCase(gi()))
    ..registerFactory(() => GetPharmacyOrderPrescriptionUseCase(gi()))
    ..registerFactory(() => SetPharmacyOrderItemPreparedUseCase(gi()))
    ..registerFactory(() => WatchPharmacyOrdersUseCase(gi()))
    ..registerFactory(() => ListStockRequestsUseCase(gi()))
    ..registerFactory(() => RespondStockRequestUseCase(gi()))
    ..registerFactory(() => ListPharmacyQuotesUseCase(gi()))
    ..registerFactory(() => CreatePharmacyQuoteUseCase(gi()))
    ..registerFactory(() => SendPharmacyQuoteUseCase(gi()))
    ..registerFactory(() => RemindPharmacyQuoteUseCase(gi()))
    ..registerFactory(() => ListCabinetConversationsUseCase(gi()))
    ..registerFactory(() => GetCabinetConversationUseCase(gi()))
    ..registerFactory(() => SendMessageCabinetUseCase(gi()));

  // Le refresh réécrit un token de login kind:"pro" : on re-scope
  // immédiatement le contexte pharmacie sinon /v1/pharmacy/* casse en 403
  // au bout des 900 s de vie du JWT pharma.
  gi<AuthInterceptor>().onTokensRefreshed = (plainDio) =>
      gi<PharmacySessionRepositoryImpl>().reselectContext(plainDio);
}

/// URL du WebSocket dérivée de l'API base (http→ws, /v1 → /v1/ws).
String _wsUrl() {
  final base = ApiConstants.baseUrl.replaceFirst('http', 'ws');
  return base.endsWith('/') ? '${base}ws' : '$base/ws';
}

void _registerUseCases(GetIt gi) {
  gi
    // auth
    ..registerFactory(() => LoginUseCase(gi()))
    ..registerFactory(() => LogoutUseCase(gi()))
    ..registerFactory(() => RegisterUseCase(gi()))
    ..registerFactory(() => GetMeUseCase(gi()))
    ..registerFactory(() => ForgotPasswordUseCase(gi()))
    ..registerFactory(() => ResetPasswordUseCase(gi()))
    // account
    ..registerFactory(() => GetAccountUseCase(gi()))
    ..registerFactory(() => AddDependentUseCase(gi()))
    ..registerFactory(() => UpdateDependentUseCase(gi()))
    ..registerFactory(() => DeleteDependentUseCase(gi()))
    ..registerFactory(() => SetConsentUseCase(gi()))
    ..registerFactory(() => GetAvatarUseCase(gi()))
    ..registerFactory(() => UpdateAvatarUseCase(gi()))
    ..registerFactory(() => UpdateNotificationPreferencesUseCase(gi()))
    ..registerFactory(() => UpdateAccountUseCase(gi()))
    ..registerFactory(() => GetCoverageUseCase(gi()))
    ..registerFactory(() => UpdateCoverageUseCase(gi()))
    ..registerFactory(() => CreateMedicalQuestionnaireUseCase(gi()))
    ..registerFactory(() => GetMedicalQuestionnaireUseCase(gi()))
    ..registerFactory(() => PatchMedicalQuestionnaireUseCase(gi()))
    ..registerFactory(() => GetActiveMedicalQuestionnaireTemplateUseCase(gi()))
    ..registerFactory(() => GetNotificationPreferencesUseCase(gi()))
    ..registerFactory(() => GetProNotificationPreferencesUseCase(gi()))
    ..registerFactory(() => UpdateProNotificationPreferencesUseCase(gi()))
    ..registerFactory(() => ListConsentsUseCase(gi()))
    ..registerFactory(() => ListDependentsUseCase(gi()))
    ..registerFactory(() => ListAccessRequestsUseCase(gi()))
    ..registerFactory(() => SendAccessRequestUseCase(gi()))
    ..registerFactory(() => RevokeAccessUseCase(gi()))
    ..registerFactory(() => AcceptAccessRequestUseCase(gi()))
    ..registerFactory(() => RefuseAccessRequestUseCase(gi()))
    ..registerFactory(() => ResendAccessRequestUseCase(gi()))
    ..registerFactory(() => CancelAccessRequestUseCase(gi()))
    ..registerFactory(() => UploadCoverageCardUseCase(gi()))
    ..registerFactory(() => GetReferringDoctorUseCase(gi()))
    ..registerFactory(() => SetReferringDoctorUseCase(gi()))
    // appointments
    ..registerFactory(() => BookAppointmentUseCase(gi()))
    ..registerFactory(() => CancelAppointmentUseCase(gi()))
    ..registerFactory(() => CheckinAppointmentUseCase(gi()))
    ..registerFactory(() => GetAppointmentByIdUseCase(gi()))
    ..registerFactory(() => GetAppointmentHistoryUseCase(gi()))
    ..registerFactory(() => GetUpcomingAppointmentsUseCase(gi()))
    ..registerFactory(() => ModifyAppointmentUseCase(gi()))
    ..registerFactory(() => GetDirectionsUseCase(gi()))
    ..registerFactory(() => GetAppointmentPreparationUseCase(gi()))
    // billing
    ..registerFactory(() => GetPendingQuotesUseCase(gi()))
    ..registerFactory(() => GetQuoteByIdUseCase(gi()))
    ..registerFactory(() => InitiateDepositUseCase(gi()))
    ..registerFactory(() => InitiateSignatureUseCase(gi()))
    ..registerFactory(() => GetQuotePaymentScheduleUseCase(gi()))
    ..registerFactory(() => GetPatientQuoteAttachmentsUseCase(gi()))
    ..registerFactory(() => GetPatientQuoteAttestationUseCase(gi()))
    ..registerFactory(() => SignPatientQuoteAttestationUseCase(gi()))
    // dashboard
    ..registerFactory(() => GetDashboardSummaryUseCase(gi()))
    ..registerFactory(() => GetDashboardLayoutUseCase(gi()))
    ..registerFactory(() => UpdateDashboardLayoutUseCase(gi()))
    // documents
    ..registerFactory(() => GetDocumentSignedUrlUseCase(gi()))
    ..registerFactory(() => GetDocumentsUseCase(gi()))
    // treatment plans (patient)
    ..registerFactory(() => ListPatientTreatmentPlansUseCase(gi()))
    ..registerFactory(() => GetPatientTreatmentPlanUseCase(gi()))
    ..registerFactory(() => UploadDocumentUseCase(gi()))
    // implant passport
    ..registerFactory(() => ListImplantPassportUseCase(gi()))
    ..registerFactory(() => ExportImplantPassportUseCase(gi()))
    ..registerFactory(() => CreateImplantUseCase(gi()))
    // messaging
    ..registerFactory(() => GetConversationMessagesUseCase(gi()))
    ..registerFactory(() => GetConversationsUseCase(gi()))
    ..registerFactory(() => MarkConversationReadUseCase(gi()))
    ..registerFactory(() => SendMessageUseCase(gi()))
    // reviews
    ..registerFactory(() => GetProviderReviewsUseCase(gi()))
    ..registerFactory(() => SubmitReviewUseCase(gi()))
    // search
    ..registerFactory(() => ParseSearchUseCase(gi()))
    ..registerFactory(() => SearchProvidersUseCase(gi()))
    ..registerFactory(() => GetProviderUseCase(gi()))
    ..registerFactory(() => SearchSlotsUseCase(gi()))
    ..registerFactory(() => HoldSlotUseCase(gi()))
    ..registerFactory(() => ConfirmBookingUseCase(gi()))
    // notifications / devices
    ..registerFactory(() => RegisterDeviceUseCase(gi()));
}

void _registerClinical(GetIt gi) {
  gi
    ..registerLazySingleton<ClinicalSessionApi>(() => ClinicalSessionApi(gi()))
    ..registerLazySingleton<PrescriptionApi>(() => PrescriptionApi(gi()))
    ..registerLazySingleton<CrTemplateApi>(() => CrTemplateApi(gi()))
    ..registerLazySingleton<ConsultationCrApi>(() => ConsultationCrApi(gi()))
    ..registerLazySingleton<ConsentTemplateApi>(
      () => ConsentTemplateApi(gi()),
    )
    ..registerLazySingleton<ClinicalSessionRepository>(
      () => ClinicalSessionRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PrescriptionRepository>(
      () => PrescriptionRepositoryImpl(gi()),
    )
    ..registerLazySingleton<MedicationReferenceRepository>(
      () => MedicationReferenceRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CrTemplateRepository>(
      () => CrTemplateRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ConsultationCrRepository>(
      () => ConsultationCrRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ConsentTemplateRepository>(
      () => ConsentTemplateRepositoryImpl(gi()),
    )
    // clinical use cases
    ..registerFactory(() => AddActUseCase(gi()))
    ..registerFactory(() => CompleteSessionUseCase(gi()))
    ..registerFactory(() => GetSessionUseCase(gi()))
    ..registerFactory(() => ListClinicalSessionsUseCase(gi()))
    ..registerFactory(() => RemoveActUseCase(gi()))
    ..registerFactory(() => SaveNoteUseCase(gi()))
    ..registerFactory(() => StartSessionUseCase(gi()))
    ..registerFactory(() => ListCrTemplatesUseCase(gi()))
    ..registerFactory(() => GetConsultationCrUseCase(gi()))
    ..registerFactory(() => SaveConsultationCrUseCase(gi()))
    ..registerFactory(() => FinalizeConsultationCrUseCase(gi()))
    ..registerFactory(() => ListConsentTemplatesUseCase(gi()))
    ..registerFactory(() => CreateConsentTemplateUseCase(gi()))
    ..registerFactory(() => PatchConsentTemplateUseCase(gi()))
    ..registerFactory(() => RenderConsentTemplateUseCase(gi()))
    // prescription use cases
    ..registerFactory(() => CreatePrescriptionUseCase(gi()))
    ..registerFactory(() => SignPrescriptionUseCase(gi()))
    ..registerFactory(() => SendPrescriptionToPharmacyUseCase(gi()))
    ..registerFactory(() => ListPrescriptionTemplatesUseCase(gi()))
    ..registerFactory(() => ApplyPrescriptionTemplateUseCase(gi()))
    ..registerFactory(() => ListPrescriptionsUseCase(gi()))
    ..registerFactory(() => RenewPrescriptionUseCase(gi()))
    ..registerFactory(() => SearchMedicationReferencesUseCase(gi()));
}

/// Registers the pro/cabinet data stack.
///
/// [includeClinical] controls whether [ConsultationApi] and
/// [ConsultationRepository] are registered — secretariat apps pass `false`.
void _registerPro(GetIt gi, {bool includeClinical = true}) {
  gi
    // APIs
    ..registerLazySingleton<CabinetInfoApi>(
      () => CabinetInfoApi(gi()),
    )
    ..registerLazySingleton<CabinetActCategoriesApi>(
      () => CabinetActCategoriesApi(gi()),
    )
    ..registerLazySingleton<MedicalRecordApi>(
      () => MedicalRecordApi(gi()),
    )
    ..registerLazySingleton<CabinetDashboardApi>(
      () => CabinetDashboardApi(gi()),
    )
    ..registerLazySingleton<PractitionerKpisApi>(
      () => PractitionerKpisApi(gi()),
    )
    ..registerLazySingleton<CabinetPatientsApi>(
      () => CabinetPatientsApi(gi()),
    )
    ..registerLazySingleton<PatientTagsApi>(
      () => PatientTagsApi(gi()),
    )
    ..registerLazySingleton<PatientAlertsApi>(
      () => PatientAlertsApi(gi()),
    )
    ..registerLazySingleton<AppointmentMotifsApi>(
      () => AppointmentMotifsApi(gi()),
    )
    ..registerLazySingleton<CabinetCorrespondentsApi>(
      () => CabinetCorrespondentsApi(gi()),
    )
    ..registerLazySingleton<PatientDocumentsApi>(
      () => PatientDocumentsApi(gi()),
    )
    ..registerLazySingleton<OrthodonticsApi>(
      () => OrthodonticsApi(gi()),
    )
    ..registerLazySingleton<SterilizationApi>(
      () => SterilizationApi(gi()),
    )
    ..registerLazySingleton<CabinetVcardApi>(
      () => CabinetVcardApi(gi()),
    )
    ..registerLazySingleton<StockItemsApi>(
      () => StockItemsApi(gi()),
    )
    ..registerLazySingleton<StockLocationsApi>(
      () => StockLocationsApi(gi()),
    )
    ..registerLazySingleton<StockImportApi>(
      () => StockImportApi(gi()),
    )
    ..registerLazySingleton<DataImportApi>(
      () => DataImportApi(gi()),
    )
    ..registerLazySingleton<LabWorkOrdersApi>(
      () => LabWorkOrdersApi(gi()),
    )
    ..registerLazySingleton<CabinetTasksApi>(
      () => CabinetTasksApi(gi()),
    )
    ..registerLazySingleton<MaintenanceApi>(
      () => MaintenanceApi(gi()),
    )
    ..registerLazySingleton<DentalChartApi>(
      () => DentalChartApi(gi()),
    )
    ..registerLazySingleton<PeriodontalChartApi>(
      () => PeriodontalChartApi(gi()),
    )
    ..registerLazySingleton<CabinetMedicalQuestionnaireApi>(
      () => CabinetMedicalQuestionnaireApi(gi()),
    )
    ..registerLazySingleton<QuestionnaireTemplateApi>(
      () => QuestionnaireTemplateApi(gi()),
    )
    ..registerLazySingleton<TreatmentPlansApi>(
      () => TreatmentPlansApi(gi()),
    )
    ..registerLazySingleton<TreatmentSessionsApi>(
      () => TreatmentSessionsApi(gi()),
    )
    ..registerLazySingleton<CabinetTeamMessagesApi>(
      () => CabinetTeamMessagesApi(gi()),
    )
    ..registerLazySingleton<CabinetAgendaApi>(
      () => CabinetAgendaApi(gi()),
    )
    ..registerLazySingleton<CabinetMessagingApi>(
      () => CabinetMessagingApi(gi()),
    )
    ..registerLazySingleton<CabinetAppointmentsApi>(
      () => CabinetAppointmentsApi(gi()),
    )
    ..registerLazySingleton<WaitingRoomApi>(
      () => WaitingRoomApi(gi()),
    )
    ..registerLazySingleton<SlotsApi>(
      () => SlotsApi(gi()),
    )
    ..registerLazySingleton<MembersApi>(
      () => MembersApi(gi()),
    )
    ..registerLazySingleton<CabinetInviteLinksApi>(
      () => CabinetInviteLinksApi(gi()),
    )
    ..registerLazySingleton<ProviderStampApi>(
      () => ProviderStampApi(gi()),
    )
    ..registerLazySingleton<SecretariatApi>(
      () => SecretariatApi(gi()),
    )
    ..registerLazySingleton<CabinetQuotesApi>(
      () => CabinetQuotesApi(gi()),
    )
    ..registerLazySingleton<InvoiceReminderApi>(
      () => InvoiceReminderApi(gi()),
    )
    ..registerLazySingleton<QuoteEventsApi>(
      () => QuoteEventsApi(gi()),
    )
    ..registerLazySingleton<QuoteAttachmentsApi>(
      () => QuoteAttachmentsApi(gi()),
    )
    ..registerLazySingleton<QuoteAttestationApi>(
      () => QuoteAttestationApi(gi()),
    )
    ..registerLazySingleton<LetterTemplatesApi>(
      () => LetterTemplatesApi(gi()),
    )
    ..registerLazySingleton<LettersApi>(
      () => LettersApi(gi()),
    )
    ..registerLazySingleton<CabinetStatsApi>(
      () => CabinetStatsApi(gi()),
    )
    ..registerLazySingleton<CabinetOpportunitiesApi>(
      () => CabinetOpportunitiesApi(gi()),
    )
    ..registerLazySingleton<CabinetPayoutsApi>(
      () => CabinetPayoutsApi(gi()),
    )
    ..registerLazySingleton<CashCollectionApi>(
      () => CashCollectionApi(gi()),
    )
    ..registerLazySingleton<AuditLogApi>(
      () => AuditLogApi(gi()),
    )
    ..registerLazySingleton<ComplianceApi>(
      () => ComplianceApi(gi()),
    )
    // Repositories
    ..registerLazySingleton<CabinetRepository>(
      () => CabinetRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetActCategoriesRepository>(
      () => CabinetActCategoriesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<MedicalRecordRepository>(
      () => MedicalRecordRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetDashboardRepository>(
      () => CabinetDashboardRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PractitionerKpisRepository>(
      () => PractitionerKpisRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetPatientsRepository>(
      () => CabinetPatientsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PatientTagsRepository>(
      () => PatientTagsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PatientAlertsRepository>(
      () => PatientAlertsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<AppointmentMotifsRepository>(
      () => AppointmentMotifsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetCorrespondentsRepository>(
      () => CabinetCorrespondentsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PatientDocumentsRepository>(
      () => PatientDocumentsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<OrthodonticsRepository>(
      () => OrthodonticsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<SterilizationRepository>(
      () => SterilizationRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetVcardRepository>(
      () => CabinetVcardRepositoryImpl(gi()),
    )
    ..registerLazySingleton<StockItemsRepository>(
      () => StockItemsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<StockLocationsRepository>(
      () => StockLocationsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<StockImportRepository>(
      () => StockImportRepositoryImpl(gi()),
    )
    ..registerLazySingleton<DataImportRepository>(
      () => DataImportRepositoryImpl(gi()),
    )
    ..registerLazySingleton<LabWorkOrdersRepository>(
      () => LabWorkOrdersRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetTasksRepository>(
      () => CabinetTasksRepositoryImpl(gi()),
    )
    ..registerLazySingleton<MaintenanceRepository>(
      () => MaintenanceRepositoryImpl(gi()),
    )
    ..registerLazySingleton<DentalChartRepository>(
      () => DentalChartRepositoryImpl(gi()),
    )
    ..registerLazySingleton<PeriodontalChartRepository>(
      () => PeriodontalChartRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetMedicalQuestionnaireRepository>(
      () => CabinetMedicalQuestionnaireRepositoryImpl(gi()),
    )
    ..registerLazySingleton<QuestionnaireTemplateRepository>(
      () => QuestionnaireTemplateRepositoryImpl(gi()),
    )
    ..registerLazySingleton<TreatmentPlansRepository>(
      () => TreatmentPlansRepositoryImpl(gi()),
    )
    ..registerLazySingleton<TreatmentSessionsRepository>(
      () => TreatmentSessionsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetTeamMessagesRepository>(
      () => CabinetTeamMessagesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetAgendaRepository>(
      () => CabinetAgendaRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetAppointmentsRepository>(
      () => CabinetAppointmentsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<WaitingRoomRepository>(
      () => WaitingRoomRepositoryImpl(gi()),
    )
    ..registerLazySingleton<WaitingListRepository>(
      () => WaitingListRepositoryImpl(gi()),
    )
    ..registerLazySingleton<SlotsRepository>(
      () => SlotsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<MembersRepository>(
      () => MembersRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetInviteLinksRepository>(
      () => CabinetInviteLinksRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ProviderStampRepository>(
      () => ProviderStampRepositoryImpl(gi()),
    )
    ..registerLazySingleton<SecretariatRepository>(
      () => SecretariatRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetQuotesRepository>(
      () => CabinetQuotesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<InvoiceReminderRepository>(
      () => InvoiceReminderRepositoryImpl(gi()),
    )
    ..registerLazySingleton<QuoteEventsRepository>(
      () => QuoteEventsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<QuoteAttachmentsRepository>(
      () => QuoteAttachmentsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<QuoteAttestationRepository>(
      () => QuoteAttestationRepositoryImpl(gi()),
    )
    ..registerLazySingleton<LetterTemplatesRepository>(
      () => LetterTemplatesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<LettersRepository>(
      () => LettersRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetStatsRepository>(
      () => CabinetStatsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetOpportunitiesRepository>(
      () => CabinetOpportunitiesRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetPayoutsRepository>(
      () => CabinetPayoutsRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CashCollectionRepository>(
      () => CashCollectionRepositoryImpl(gi()),
    )
    ..registerLazySingleton<AuditLogRepository>(
      () => AuditLogRepositoryImpl(gi()),
    )
    ..registerLazySingleton<ComplianceRepository>(
      () => ComplianceRepositoryImpl(gi()),
    )
    ..registerLazySingleton<CabinetMessageRepository>(
      () => CabinetMessageRepositoryImpl(gi()),
    )
    ..registerLazySingleton<TodayNotesApi>(() => TodayNotesApi(gi()))
    ..registerLazySingleton<TodayNotesRepository>(
      () => TodayNotesRepositoryImpl(gi()),
    );

  // Pro use cases (non-clinical — available to both praticien and secrétariat)
  gi
    ..registerFactory(() => UpdateCabinetUseCase(gi()))
    ..registerFactory(() => GetProDashboardSummaryUseCase(gi()))
    ..registerFactory(() => GetMyKpisUseCase(gi()))
    ..registerFactory(() => GetCabinetAgendaUseCase(gi()))
    ..registerFactory(() => ListCabinetPractitionersUseCase(gi()))
    ..registerFactory(() => ConfirmAppointmentUseCase(gi()))
    ..registerFactory(() => CabinetCheckinAppointmentUseCase(gi()))
    ..registerFactory(() => CancelCabinetAppointmentUseCase(gi()))
    ..registerFactory(() => ListCabinetAppointmentsUseCase(gi()))
    ..registerFactory(() => CreateCabinetAppointmentUseCase(gi()))
    ..registerFactory(() => RescheduleAppointmentUseCase(gi()))
    ..registerFactory(() => CreateAppointmentSeriesUseCase(gi()))
    ..registerFactory(() => ListCabinetPatientsUseCase(gi()))
    ..registerFactory(() => CreateCabinetPatientUseCase(gi()))
    ..registerFactory(() => ListPatientTagsUseCase(gi()))
    ..registerFactory(() => ListPatientAlertsUseCase(gi()))
    ..registerFactory(() => CreatePatientTagUseCase(gi()))
    ..registerFactory(() => DeletePatientTagUseCase(gi()))
    ..registerFactory(() => ListAppointmentMotifsUseCase(gi()))
    ..registerFactory(() => CreateAppointmentMotifUseCase(gi()))
    ..registerFactory(() => UpdateAppointmentMotifUseCase(gi()))
    ..registerFactory(() => DeleteAppointmentMotifUseCase(gi()))
    ..registerFactory(() => ListCabinetCorrespondentsUseCase(gi()))
    ..registerFactory(() => CreateCabinetCorrespondentUseCase(gi()))
    ..registerFactory(() => UpdateCabinetCorrespondentUseCase(gi()))
    ..registerFactory(() => DeleteCabinetCorrespondentUseCase(gi()))
    ..registerFactory(() => GetCorrespondentStatsUseCase(gi()))
    ..registerFactory(() => ListPatientDocumentsUseCase(gi()))
    ..registerFactory(() => GetPatientDocumentsPageUseCase(gi()))
    ..registerFactory(() => UploadPatientDocumentUseCase(gi()))
    ..registerFactory(() => GetPatientDocumentDownloadUrlUseCase(gi()))
    ..registerFactory(() => ListOrthodonticTreatmentsUseCase(gi()))
    ..registerFactory(() => AddOrthodonticStepUseCase(gi()))
    ..registerFactory(() => ListSterilizationCyclesUseCase(gi()))
    ..registerFactory(() => AddSterilizedPouchUseCase(gi()))
    ..registerFactory(() => GetSterilizationLabelsPdfUseCase(gi()))
    ..registerFactory(() => GetCabinetVcardUseCase(gi()))
    ..registerFactory(() => GetCabinetVcardQrPngUseCase(gi()))
    ..registerFactory(() => ConfirmSterilizedPouchUseUseCase(gi()))
    ..registerFactory(() => ListStockItemsUseCase(gi()))
    ..registerFactory(() => AddStockMovementUseCase(gi()))
    ..registerFactory(() => ListStockLocationsUseCase(gi()))
    ..registerFactory(() => CreateStockLocationUseCase(gi()))
    ..registerFactory(() => DeleteStockLocationUseCase(gi()))
    ..registerFactory(() => ListItemLocationsUseCase(gi()))
    ..registerFactory(() => TransferStockUseCase(gi()))
    ..registerFactory(() => SetItemLocationThresholdUseCase(gi()))
    ..registerFactory(() => ImportStockCsvUseCase(gi()))
    ..registerFactory(() => UploadDataImportUseCase(gi()))
    ..registerFactory(() => DryRunDataImportUseCase(gi()))
    ..registerFactory(() => RunDataImportUseCase(gi()))
    ..registerFactory(() => GetDataImportStatusUseCase(gi()))
    ..registerFactory(() => CreateLabWorkOrderUseCase(gi()))
    ..registerFactory(() => ListLabWorkOrdersUseCase(gi()))
    ..registerFactory(() => ListLabPriceListUseCase(gi()))
    ..registerFactory(() => ListTodayLabWorkOrdersUseCase(gi()))
    ..registerFactory(() => UpdateLabWorkOrderStatusUseCase(gi()))
    ..registerFactory(() => RelaunchLabWorkOrderUseCase(gi()))
    ..registerFactory(() => ListCabinetTasksUseCase(gi()))
    ..registerFactory(() => CreateCabinetTaskUseCase(gi()))
    ..registerFactory(() => CreateAppointmentTaskUseCase(gi()))
    ..registerFactory(() => CompleteCabinetTaskUseCase(gi()))
    ..registerFactory(() => GetMaintenanceStatsUseCase(gi()))
    ..registerFactory(() => ListEquipmentUseCase(gi()))
    ..registerFactory(() => ListMaintenanceTicketsUseCase(gi()))
    ..registerFactory(() => CreateMaintenanceTicketUseCase(gi()))
    ..registerFactory(() => UploadMaintenancePhotoUseCase(gi()))
    ..registerFactory(() => GetDentalChartUseCase(gi()))
    ..registerFactory(() => PutDentalChartUseCase(gi()))
    ..registerFactory(() => GetPeriodontalChartUseCase(gi()))
    ..registerFactory(() => PutPeriodontalChartUseCase(gi()))
    ..registerFactory(() => GetCabinetMedicalQuestionnaireUseCase(gi()))
    ..registerFactory(() => ReviewMedicalQuestionnaireUseCase(gi()))
    ..registerFactory(() => ListQuestionnaireTemplatesUseCase(gi()))
    ..registerFactory(() => CreateQuestionnaireTemplateUseCase(gi()))
    ..registerFactory(() => PatchQuestionnaireTemplateUseCase(gi()))
    ..registerFactory(() => DeleteQuestionnaireTemplateUseCase(gi()))
    ..registerFactory(() => ListTreatmentPlansUseCase(gi()))
    ..registerFactory(() => CreateTreatmentPlanUseCase(gi()))
    ..registerFactory(() => CreateTreatmentPhaseUseCase(gi()))
    ..registerFactory(() => UpdateTreatmentPhaseStatusUseCase(gi()))
    ..registerFactory(() => ProposeTreatmentSessionsUseCase(gi()))
    ..registerFactory(() => ProposeSessionSlotsUseCase(gi()))
    ..registerFactory(() => ScheduleTreatmentSessionUseCase(gi()))
    ..registerFactory(() => ListCabinetTeamMessagesUseCase(gi()))
    ..registerFactory(() => ListPinnedCabinetTeamMessagesUseCase(gi()))
    ..registerFactory(() => SendCabinetTeamMessageUseCase(gi()))
    ..registerFactory(() => PinCabinetTeamMessageUseCase(gi()))
    ..registerFactory(() => UnpinCabinetTeamMessageUseCase(gi()))
    ..registerFactory(() => GetCabinetPatientUseCase(gi()))
    ..registerFactory(() => UpdatePatientNotesUseCase(gi()))
    ..registerFactory(() => ListPatientNotesUseCase(gi()))
    ..registerFactory(() => ListWaitingRoomUseCase(gi()))
    ..registerFactory(() => CallNextUseCase(gi()))
    ..registerFactory(() => NotifyWaitingRoomPractitionerUseCase(gi()))
    ..registerFactory(() => ListCabinetQuotesUseCase(gi()))
    ..registerFactory(() => CreateCabinetQuoteUseCase(gi()))
    ..registerFactory(() => GetCabinetActivityStatsUseCase(gi()))
    ..registerFactory(() => GetCabinetPayoutsUseCase(gi()))
    ..registerFactory(() => MarkPayoutReconciledUseCase(gi()))
    ..registerFactory(() => FlagPayoutToAccountantUseCase(gi()))
    ..registerFactory(() => GetCabinetBillingStatsUseCase(gi()))
    ..registerFactory(() => GetCabinetLabStatsUseCase(gi()))
    ..registerFactory(() => GetCabinetOpportunitiesUseCase(gi()))
    ..registerFactory(() => GetCashCollectionSummaryUseCase(gi()))
    ..registerFactory(() => GetAuditLogUseCase(gi()))
    ..registerFactory(() => ListComplianceItemsUseCase(gi()))
    ..registerFactory(() => CreateComplianceItemUseCase(gi()))
    ..registerFactory(() => CompleteComplianceItemUseCase(gi()))
    ..registerFactory(() => AttachComplianceEvidenceUseCase(gi()))
    ..registerFactory(() => DeclareCustomDeviceUseCase(gi()))
    ..registerFactory(() => GetCabinetQuoteUseCase(gi()))
    ..registerFactory(() => SendCabinetQuoteUseCase(gi()))
    ..registerFactory(() => RemindCabinetQuoteUseCase(gi()))
    ..registerFactory(() => SendInvoiceReminderUseCase(gi()))
    ..registerFactory(() => ListInvoiceRemindersUseCase(gi()))
    ..registerFactory(() => ListCabinetQuoteEventsUseCase(gi()))
    ..registerFactory(() => ListQuoteAttachmentsUseCase(gi()))
    ..registerFactory(() => CreateQuoteAttachmentUseCase(gi()))
    ..registerFactory(() => DeleteQuoteAttachmentUseCase(gi()))
    ..registerFactory(() => GetQuoteAttestationUseCase(gi()))
    ..registerFactory(() => CreateQuoteAttestationUseCase(gi()))
    ..registerFactory(() => ListLetterTemplatesUseCase(gi()))
    ..registerFactory(() => ImportLetterTemplateUseCase(gi()))
    ..registerFactory(() => GenerateLetterUseCase(gi()))
    ..registerFactory(() => ListBookableSlotsUseCase(gi()))
    ..registerFactory(() => CreateSlotUseCase(gi()))
    ..registerFactory(() => ListWaitingListUseCase(gi()))
    ..registerFactory(() => OfferSlotToWaitingPatientUseCase(gi()))
    ..registerFactory(() => ListMembersUseCase(gi()))
    ..registerFactory(() => InviteMemberUseCase(gi()))
    ..registerFactory(() => UpdateMemberRoleUseCase(gi()))
    ..registerFactory(() => CreateInviteLinkUseCase(gi()))
    ..registerFactory(() => UploadProviderSignatureUseCase(gi()))
    ..registerFactory(() => UploadProviderStampUseCase(gi()))
    ..registerFactory(() => ListSecretariatsUseCase(gi()))
    ..registerFactory(() => AddSecretariatUseCase(gi()))
    ..registerFactory(() => ListSecretariatMembersUseCase(gi()))
    ..registerFactory(() => ListCabinetConversationsUseCase(gi()))
    ..registerFactory(() => GetCabinetConversationUseCase(gi()))
    ..registerFactory(() => SendMessageCabinetUseCase(gi()))
    ..registerFactory(() => ConvertConversationToAppointmentUseCase(gi()))
    ..registerFactory(() => AssignCabinetConversationUseCase(gi()))
    ..registerFactory(() => UpdateConversationQualificationUseCase(gi()))
    ..registerFactory(() => GetMedicalRecordUseCase(gi()))
    ..registerFactory(() => GetTodayNotesUseCase(gi()));

  // Demandes de stock vers les pharmacies (émission côté cabinet, lot B5).
  gi
    ..registerLazySingleton<PharmacyStockApi>(
      () => PharmacyStockApi(gi(), basePath: '/cabinet'),
    )
    ..registerLazySingleton<StockRequestsRepository>(
      () => StockRequestsRepositoryImpl(gi()),
    )
    ..registerFactory(() => ListStockRequestsUseCase(gi()))
    ..registerFactory(() => CreateStockRequestUseCase(gi()))
    ..registerFactory(() => ResendStockRequestUseCase(gi()))
    ..registerFactory(() => CancelStockRequestUseCase(gi()));

  // Briefs cabinet jour/semaine/prothèses (#7191/#7192) — accès
  // cabinet-wide, pas de garde `includeClinical` (secrétariat inclus).
  gi
    ..registerLazySingleton<CabinetBriefsApi>(
      () => CabinetBriefsApi(gi()),
    )
    ..registerLazySingleton<CabinetBriefsRepository>(
      () => CabinetBriefsRepositoryImpl(gi()),
    )
    ..registerFactory(() => GetCabinetBriefUseCase(gi()))
    ..registerFactory(() => GetCabinetBriefPdfUseCase(gi()));

  // Planning équipe / congés (#7143/#7144) — accès cabinet-wide, pas de
  // garde `includeClinical` (secrétariat inclus).
  gi
    ..registerLazySingleton<LeaveRequestsApi>(
      () => LeaveRequestsApi(gi()),
    )
    ..registerLazySingleton<LeaveRequestsRepository>(
      () => LeaveRequestsRepositoryImpl(gi()),
    )
    ..registerFactory(() => ListLeaveRequestsUseCase(gi()))
    ..registerFactory(() => CreateLeaveRequestUseCase(gi()))
    ..registerFactory(() => DecideLeaveRequestUseCase(gi()))
    ..registerFactory(() => CancelLeaveRequestUseCase(gi()));

  if (includeClinical) {
    gi
      ..registerLazySingleton<ConsultationApi>(
        () => ConsultationApi(gi()),
      )
      ..registerLazySingleton<ConsultationRepository>(
        () => ConsultationRepositoryImpl(gi()),
      )
      ..registerFactory(() => StartConsultationUseCase(gi()));
  }
}
