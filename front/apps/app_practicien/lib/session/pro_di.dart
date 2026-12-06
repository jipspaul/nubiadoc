import 'package:get_it/get_it.dart';
import 'package:nubia_app_shell/nubia_app_shell.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:nubia_data/nubia_data.dart';

import '../features/agenda/agenda_bloc.dart';
import '../features/cabinet_messaging/cabinet_messaging_bloc.dart';
import '../features/dashboard/dashboard_bloc.dart';
import '../features/dashboard/dashboard_layout_cubit.dart';
import '../features/dashboard/kpi_tiles_cubit.dart';
import '../features/dashboard/prostheses_today_bloc.dart';
import '../features/dashboard/today_notes_bloc.dart';
import '../features/consultation_clinique/consultation_clinique_bloc.dart';
import '../features/consent_templates/consent_templates_bloc.dart';
import '../features/questionnaire_templates/questionnaire_templates_bloc.dart';
import '../features/courriers/letter_compose_cubit.dart';
import '../features/devis/devis_bloc.dart';
import '../features/devis/invoice_reminder_cubit.dart';
import '../features/devis/quote_documents_cubit.dart';
import '../features/devis/quote_events_cubit.dart';
import '../features/ordonnances/ordonnances_bloc.dart';
import '../features/ordonnances/send_to_pharmacy_cubit.dart';
import '../features/patients/patients_bloc.dart';
import '../features/cabinet/act_categories_cubit.dart';
import '../features/cabinet/cabinet_info_cubit.dart';
import '../features/register/pro_register_cubit.dart';
import '../features/consultation_clinique/ccam_picker.dart';
import '../features/consultation_clinique/api_get_acts_use_case.dart';
import '../features/stock/stock_bloc.dart';
import '../features/lab_work/lab_margin_cubit.dart';
import '../features/lab_work/lab_stats_cubit.dart';
import '../features/lab_work/lab_work_orders_bloc.dart';
import '../features/notification_prefs/notification_prefs_cubit.dart';
import '../features/tasks/tasks_bloc.dart';
import '../features/mes_conges/mes_conges_bloc.dart';
import '../features/cabinet_brief/cabinet_brief_bloc.dart';
import '../features/stock/stock_inventory_bloc.dart';
import '../features/stock/stock_locations_bloc.dart';
import '../features/waiting_room/waiting_room_bloc.dart';
import 'pro_auth_cubit.dart';

/// Id du praticien connecté (`AuthSession.practitionerId`), `null` tant que
/// la session n'est pas authentifiée (#6213 : ces blocs sont factory-créés,
/// la session est donc lue au moment de l'instanciation plutôt qu'injectée
/// une fois pour toutes). `practitionerId` — jamais `userId` (#6251) : ce
/// dernier identifie l'`app_user`, pas l'entité `practitioner` que porte
/// `appointment.practitioner_id` ; l'utiliser envoyait un id qui ne pouvait
/// jamais matcher côté API (agenda entièrement vide, voire `400` quand la
/// session stub `userId:'me'` fuitait tel quel dans la query).
String? _currentPractitionerId(GetIt gi) => switch (gi<ProAuthCubit>().state) {
      AuthAuthenticated(:final session) => session.practitionerId,
      _ => null,
    };

void registerPro(GetIt gi) {
  gi.registerLazySingleton<ProAuthCubit>(
    () => ProAuthCubit(
      login: gi<LoginUseCase>(),
      logout: gi<LogoutUseCase>(),
      tokenStorage: gi<TokenStorage>(),
      deviceRegistration: gi<DeviceRegistrationService>(),
      api: gi<ApiClient>(),
      app: 'practicien',
    ),
  );

  gi.registerFactory<ProRegisterUseCase>(
    () => ProRegisterUseCase(gi<AuthRepository>()),
  );

  gi.registerFactory<ProRegisterCubit>(
    () => ProRegisterCubit(
      register: gi<ProRegisterUseCase>(),
      authCubit: gi<ProAuthCubit>(),
    ),
  );

  gi.registerFactory<CabinetInfoCubit>(
    () => CabinetInfoCubit(
      getCabinet: gi<GetCabinetUseCase>(),
      updateCabinet: gi<UpdateCabinetUseCase>(),
    ),
  );

  gi.registerFactory<GetActCategoriesUseCase>(
    () => GetActCategoriesUseCase(gi<CabinetActCategoriesRepository>()),
  );

  gi.registerFactory<UpdateActCategoriesUseCase>(
    () => UpdateActCategoriesUseCase(gi<CabinetActCategoriesRepository>()),
  );

  gi.registerFactory<ActCategoriesCubit>(
    () => ActCategoriesCubit(
      get: gi<GetActCategoriesUseCase>(),
      update: gi<UpdateActCategoriesUseCase>(),
    ),
  );

  gi.registerFactory<DashboardBloc>(
    () => DashboardBloc(
      getSummary: gi<GetProDashboardSummaryUseCase>(),
      startConsultation: gi<StartConsultationUseCase>(),
      practitionerId: _currentPractitionerId(gi),
    ),
  );

  gi.registerFactory<TodayNotesBloc>(
    () => TodayNotesBloc(getTodayNotes: gi<GetTodayNotesUseCase>()),
  );

  gi.registerFactory<ProsthesesTodayBloc>(
    () => ProsthesesTodayBloc(listToday: gi<ListTodayLabWorkOrdersUseCase>()),
  );

  gi.registerFactory<KpiTilesCubit>(
    () => KpiTilesCubit(getMyKpis: gi<GetMyKpisUseCase>()),
  );

  gi.registerFactory<DashboardLayoutCubit>(
    () => DashboardLayoutCubit(
      get: gi<GetDashboardLayoutUseCase>(),
      update: gi<UpdateDashboardLayoutUseCase>(),
    ),
  );

  gi.registerFactory<OpportunitiesCubit>(
    () => OpportunitiesCubit(
      getOpportunities: gi<GetCabinetOpportunitiesUseCase>(),
    ),
  );

  gi.registerFactory<WaitingRoomBloc>(
    () => WaitingRoomBloc(
      listWaitingRoom: gi<ListWaitingRoomUseCase>(),
      callNext: gi<CallNextUseCase>(),
      getMedicalRecord: gi<GetMedicalRecordUseCase>(),
      getCabinetPatient: gi<GetCabinetPatientUseCase>(),
    ),
  );

  gi.registerFactory<AgendaBloc>(
    () => AgendaBloc(
      getAgenda: gi<GetCabinetAgendaUseCase>(),
      confirmAppointment: gi<ConfirmAppointmentUseCase>(),
      startConsultation: gi<StartConsultationUseCase>(),
      createAppointmentSeries: gi<CreateAppointmentSeriesUseCase>(),
      cancelAppointment: gi<CancelCabinetAppointmentUseCase>(),
      authCubit: gi<ProAuthCubit>(),
    ),
  );

  gi.registerFactory<CabinetBriefBloc>(
    () => CabinetBriefBloc(
      getBrief: gi<GetCabinetBriefUseCase>(),
      getBriefPdf: gi<GetCabinetBriefPdfUseCase>(),
    ),
  );

  gi.registerFactory<CabinetMessagingBloc>(
    () => CabinetMessagingBloc(
      listConversations: gi<ListCabinetConversationsUseCase>(),
      getMessages: gi<GetCabinetConversationUseCase>(),
      sendMessage: gi<SendMessageCabinetUseCase>(),
      convertToAppointment: gi<ConvertConversationToAppointmentUseCase>(),
    ),
  );

  gi.registerFactory<GetActsUseCase>(
    () => ApiGetActsUseCase(gi<ClinicalSessionApi>()),
  );
  gi.registerFactory<FavoriteActsUseCase>(
    () => ApiFavoriteActsUseCase(gi<ClinicalSessionApi>()),
  );

  gi.registerFactory<ConsultationCliniqueBloc>(
    () => ConsultationCliniqueBloc(
      getSession: gi<GetSessionUseCase>(),
      addAct: gi<AddActUseCase>(),
      completeSession: gi<CompleteSessionUseCase>(),
      listSessions: gi<ListClinicalSessionsUseCase>(),
      saveNote: gi<SaveNoteUseCase>(),
      currentPractitionerId: _currentPractitionerId(gi),
    ),
  );

  gi.registerFactory<SendToPharmacyCubit>(
    () => SendToPharmacyCubit(
      getPatientPharmacy: gi<GetPatientPharmacyUseCase>(),
      sendToPharmacy: gi<SendPrescriptionToPharmacyUseCase>(),
    ),
  );

  gi.registerFactory<OrdonnancesBloc>(
    () => OrdonnancesBloc(
      create: gi<CreatePrescriptionUseCase>(),
      sign: gi<SignPrescriptionUseCase>(),
      listTemplates: gi<ListPrescriptionTemplatesUseCase>(),
      applyTemplate: gi<ApplyPrescriptionTemplateUseCase>(),
      list: gi<ListPrescriptionsUseCase>(),
      renew: gi<RenewPrescriptionUseCase>(),
    ),
  );

  gi.registerFactory<LetterComposeCubit>(
    () => LetterComposeCubit(
      listTemplates: gi<ListLetterTemplatesUseCase>(),
      getPatient: gi<GetCabinetPatientUseCase>(),
      generateLetter: gi<GenerateLetterUseCase>(),
      importTemplate: gi<ImportLetterTemplateUseCase>(),
    ),
  );

  gi.registerFactory<DevisBloc>(
    () => DevisBloc(
      list: gi<ListCabinetQuotesUseCase>(),
      getById: gi<GetCabinetQuoteUseCase>(),
      send: gi<SendCabinetQuoteUseCase>(),
      create: gi<CreateCabinetQuoteUseCase>(),
    ),
  );

  gi.registerFactory<InvoiceReminderCubit>(
    () => InvoiceReminderCubit(
      listReminders: gi<ListInvoiceRemindersUseCase>(),
      sendReminder: gi<SendInvoiceReminderUseCase>(),
    ),
  );

  gi.registerFactory<QuoteEventsCubit>(
    () => QuoteEventsCubit(
      listEvents: gi<ListCabinetQuoteEventsUseCase>(),
    ),
  );

  gi.registerFactory<QuoteDocumentsCubit>(
    () => QuoteDocumentsCubit(
      listAttachments: gi<ListQuoteAttachmentsUseCase>(),
      createAttachment: gi<CreateQuoteAttachmentUseCase>(),
      deleteAttachment: gi<DeleteQuoteAttachmentUseCase>(),
      getAttestation: gi<GetQuoteAttestationUseCase>(),
      createAttestation: gi<CreateQuoteAttestationUseCase>(),
      listPatientDocuments: gi<ListPatientDocumentsUseCase>(),
      listLetterTemplates: gi<ListLetterTemplatesUseCase>(),
      listConsentTemplates: gi<ListConsentTemplatesUseCase>(),
      renderConsentTemplate: gi<RenderConsentTemplateUseCase>(),
    ),
  );

  gi.registerFactory<ConsentTemplatesBloc>(
    () => ConsentTemplatesBloc(
      listTemplates: gi<ListConsentTemplatesUseCase>(),
      createTemplate: gi<CreateConsentTemplateUseCase>(),
      patchTemplate: gi<PatchConsentTemplateUseCase>(),
    ),
  );

  gi.registerFactory<QuestionnaireTemplatesBloc>(
    () => QuestionnaireTemplatesBloc(
      listTemplates: gi<ListQuestionnaireTemplatesUseCase>(),
      createTemplate: gi<CreateQuestionnaireTemplateUseCase>(),
      patchTemplate: gi<PatchQuestionnaireTemplateUseCase>(),
    ),
  );

  gi.registerFactory<ListPatientJournalUseCase>(
    () => ListPatientJournalUseCase(
      listClinicalSessions: gi<ListClinicalSessionsUseCase>(),
      listPrescriptions: gi<ListPrescriptionsUseCase>(),
      listCabinetQuotes: gi<ListCabinetQuotesUseCase>(),
      listPatientDocuments: gi<ListPatientDocumentsUseCase>(),
      listCabinetAppointments: gi<ListCabinetAppointmentsUseCase>(),
    ),
  );

  gi.registerFactory<PatientsBloc>(
    () => PatientsBloc(
      listPatients: gi<ListCabinetPatientsUseCase>(),
      getPatient: gi<GetCabinetPatientUseCase>(),
      updateNotes: gi<UpdatePatientNotesUseCase>(),
      listNotes: gi<ListPatientNotesUseCase>(),
      listAppointments: gi<ListCabinetAppointmentsUseCase>(),
      startConsultation: gi<StartConsultationUseCase>(),
    ),
  );

  gi.registerFactory<StockBloc>(
    () => StockBloc(
      list: gi<ListStockRequestsUseCase>(),
      create: gi<CreateStockRequestUseCase>(),
    ),
  );

  gi.registerFactory<StockInventoryBloc>(
    () => StockInventoryBloc(
      list: gi<ListStockItemsUseCase>(),
      addMovement: gi<AddStockMovementUseCase>(),
    ),
  );

  gi.registerFactory<StockLocationsBloc>(
    () => StockLocationsBloc(
      listLocations: gi<ListStockLocationsUseCase>(),
      listItems: gi<ListStockItemsUseCase>(),
      listItemLocations: gi<ListItemLocationsUseCase>(),
      createLocation: gi<CreateStockLocationUseCase>(),
      deleteLocation: gi<DeleteStockLocationUseCase>(),
      transfer: gi<TransferStockUseCase>(),
      setThreshold: gi<SetItemLocationThresholdUseCase>(),
    ),
  );

  gi.registerFactory<LabWorkOrdersBloc>(
    () => LabWorkOrdersBloc(
      list: gi<ListLabWorkOrdersUseCase>(),
      updateStatus: gi<UpdateLabWorkOrderStatusUseCase>(),
      relaunch: gi<RelaunchLabWorkOrderUseCase>(),
      create: gi<CreateLabWorkOrderUseCase>(),
    ),
  );

  gi.registerFactory<LabMarginCubit>(
    () => LabMarginCubit(getLabStats: gi<GetCabinetLabStatsUseCase>()),
  );

  gi.registerFactory<LabStatsCubit>(
    () => LabStatsCubit(getLabStats: gi<GetCabinetLabStatsUseCase>()),
  );

  gi.registerFactory<TasksBloc>(
    () => TasksBloc(
      listTasks: gi<ListCabinetTasksUseCase>(),
      createTask: gi<CreateCabinetTaskUseCase>(),
      completeTask: gi<CompleteCabinetTaskUseCase>(),
    ),
  );

  gi.registerFactory<MesCongesBloc>(
    () => MesCongesBloc(
      listLeaveRequests: gi<ListLeaveRequestsUseCase>(),
      createLeaveRequest: gi<CreateLeaveRequestUseCase>(),
      cancelLeaveRequest: gi<CancelLeaveRequestUseCase>(),
    ),
  );

  gi.registerFactory<NotificationPrefsCubit>(
    () => NotificationPrefsCubit(
      get: gi<GetProNotificationPreferencesUseCase>(),
      update: gi<UpdateProNotificationPreferencesUseCase>(),
    ),
  );
}
