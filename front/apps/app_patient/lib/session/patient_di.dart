import 'package:get_it/get_it.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../features/account_setup/account_setup_cubit.dart';
import '../features/coverage_setup/coverage_setup_cubit.dart';
import '../features/dependents/dependents_cubit.dart';
import '../features/dependents/incoming_request_cubit.dart';
import '../features/consents/consents_cubit.dart';
import '../features/implant_passport/implant_detail_cubit.dart';
import '../features/implant_passport/implant_passport_cubit.dart';
import '../features/notification_prefs/notification_prefs_cubit.dart';
import '../features/appointments/appointments_bloc.dart';
import '../features/dashboard/dashboard_bloc.dart';
import '../features/signup/signup_cubit.dart';
import '../features/forgot_password/forgot_password_cubit.dart';
import '../features/reset_password/reset_password_cubit.dart';
import '../features/documents/documents_bloc.dart';
import '../features/financial/financial_bloc.dart';
import '../features/mes_rdv/mes_rdv_bloc.dart';
import '../features/mes_rdv/modify_rdv_bloc.dart';
import '../features/mes_rdv/prepare_rdv_page.dart';
import '../features/messaging/messaging_bloc.dart';
import '../features/home/home_bloc.dart';
import '../features/home_care/home_care_list_cubit.dart';
import '../features/home_care/home_care_request_cubit.dart';
import '../features/home_care/home_care_tracking_cubit.dart';
import '../features/notifications/notifications_bloc.dart';
import '../features/oubliettes/oubliettes_bloc.dart';
import '../features/pharmacy/my_pharmacy_cubit.dart';
import '../features/pharmacy/pharmacy_search_cubit.dart';
import '../features/pharmacy_quotes/pharmacy_quotes_bloc.dart';
import '../features/referring_doctor/referring_doctor_cubit.dart';
import '../features/referring_doctor/referring_doctor_search_cubit.dart';
import '../features/pharmacy_orders/orders_bloc.dart';
import '../features/pharmacy_orders/send_prescription_cubit.dart';
import '../features/prescriptions/prescriptions_cubit.dart';
import '../features/treatment_plans/treatment_plans_bloc.dart';
import '../features/profile/profile_bloc.dart';
import '../features/reviews/reviews_bloc.dart';
import 'auth_cubit.dart';

/// Registers patient-app blocs/cubits on top of registerCore + registerData.
void registerPatient(GetIt gi) {
  gi.registerLazySingleton<PrepareRdvPrefsService>(
    () => KvStorePrepareRdvPrefsService(gi<KvStore>()),
  );

  gi.registerFactory<MyPharmacyCubit>(
    () => MyPharmacyCubit(
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
      setMyPharmacy: gi<SetMyPharmacyUseCase>(),
    ),
  );

  gi.registerFactory<PharmacySearchCubit>(
    () => PharmacySearchCubit(search: gi<SearchPharmaciesUseCase>()),
  );

  gi.registerFactory<PharmacyQuotesBloc>(
    () => PharmacyQuotesBloc(
      list: gi<ListPharmacyQuotesUseCase>(),
      decide: gi<DecidePharmacyQuoteUseCase>(),
    ),
  );

  gi.registerFactory<ReferringDoctorCubit>(
    () => ReferringDoctorCubit(
      getReferringDoctor: gi<GetReferringDoctorUseCase>(),
      setReferringDoctor: gi<SetReferringDoctorUseCase>(),
    ),
  );

  gi.registerFactory<ReferringDoctorSearchCubit>(
    () => ReferringDoctorSearchCubit(search: gi<SearchProvidersUseCase>()),
  );

  gi.registerFactory<PatientOrdersBloc>(
    () => PatientOrdersBloc(list: gi<ListPatientPharmacyOrdersUseCase>()),
  );

  gi.registerFactory<PatientOrderDetailCubit>(
    () => PatientOrderDetailCubit(
      get: gi<GetPatientPharmacyOrderUseCase>(),
      watch: gi<WatchPatientPharmacyOrderUseCase>(),
      pickupToken: gi<GetPickupTokenUseCase>(),
      cancel: gi<CancelPharmacyOrderUseCase>(),
    ),
  );

  gi.registerFactory<PatientTreatmentPlansBloc>(
    () => PatientTreatmentPlansBloc(
      list: gi<ListPatientTreatmentPlansUseCase>(),
    ),
  );

  gi.registerFactory<PatientTreatmentPlanDetailCubit>(
    () => PatientTreatmentPlanDetailCubit(
      get: gi<GetPatientTreatmentPlanUseCase>(),
    ),
  );

  gi.registerFactory<SendPrescriptionCubit>(
    () => SendPrescriptionCubit(
      listPrescriptions: gi<ListMyPrescriptionsUseCase>(),
      listPharmacyOrders: gi<ListPatientPharmacyOrdersUseCase>(),
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
      createOrder: gi<CreatePharmacyOrderUseCase>(),
    ),
  );

  gi.registerFactory<PrescriptionsCubit>(
    () => PrescriptionsCubit(
      listPrescriptions: gi<ListMyPrescriptionsUseCase>(),
      getDocumentSignedUrl: gi<GetDocumentSignedUrlUseCase>(),
    ),
  );

  gi.registerLazySingleton<AuthCubit>(
    () => AuthCubit(
      login: gi<LoginUseCase>(),
      getAccount: gi<GetAccountUseCase>(),
      logout: gi<LogoutUseCase>(),
      tokenStorage: gi<TokenStorage>(),
      deviceRegistration: gi<DeviceRegistrationService>(),
    ),
  );

  gi.registerFactory<SignupCubit>(
    () => SignupCubit(
      register: gi<RegisterUseCase>(),
      authCubit: gi<AuthCubit>(),
    ),
  );

  gi.registerFactory<ForgotPasswordCubit>(
    () => ForgotPasswordCubit(forgotPassword: gi<ForgotPasswordUseCase>()),
  );

  gi.registerFactory<ResetPasswordCubit>(
    () => ResetPasswordCubit(resetPassword: gi<ResetPasswordUseCase>()),
  );

  gi.registerFactory<AccountSetupCubit>(
    () => AccountSetupCubit(updateAccount: gi<UpdateAccountUseCase>()),
  );

  gi.registerFactory<CoverageSetupCubit>(
    () => CoverageSetupCubit(
      getCoverage: gi<GetCoverageUseCase>(),
      updateCoverage: gi<UpdateCoverageUseCase>(),
    ),
  );

  gi.registerFactory<DashboardBloc>(
    () => DashboardBloc(getDashboardSummary: gi<GetDashboardSummaryUseCase>()),
  );

  gi.registerFactory<AppointmentsBloc>(
    () => AppointmentsBloc(
      searchProviders: gi<SearchProvidersUseCase>(),
      getProvider: gi<GetProviderUseCase>(),
      searchSlots: gi<SearchSlotsUseCase>(),
      holdSlot: gi<HoldSlotUseCase>(),
      confirmBooking: gi<ConfirmBookingUseCase>(),
      register: gi<RegisterUseCase>(),
      updateAccount: gi<UpdateAccountUseCase>(),
      updateNotificationPreferences: gi<UpdateNotificationPreferencesUseCase>(),
      authCubit: gi<AuthCubit>(),
    ),
  );

  gi.registerFactory<MesRdvBloc>(
    () => MesRdvBloc(
      getUpcoming: gi<GetUpcomingAppointmentsUseCase>(),
      getHistory: gi<GetAppointmentHistoryUseCase>(),
      cancel: gi<CancelAppointmentUseCase>(),
      checkin: gi<CheckinAppointmentUseCase>(),
    ),
  );

  gi.registerFactory<ModifyRdvBloc>(
    () => ModifyRdvBloc(
      getAppointment: gi<GetAppointmentByIdUseCase>(),
      searchSlots: gi<SearchSlotsUseCase>(),
      modifyAppointment: gi<ModifyAppointmentUseCase>(),
    ),
  );

  gi.registerFactory<ProfileBloc>(
    () => ProfileBloc(
      getAccount: gi<GetAccountUseCase>(),
      updateAccount: gi<UpdateAccountUseCase>(),
      userSettings: gi<UserSettingsRepository>(),
      notificationRepo: gi<NotificationRepository>(),
      getPendingQuotes: gi<GetPendingQuotesUseCase>(),
      getCoverage: gi<GetCoverageUseCase>(),
      getReferringDoctor: gi<GetReferringDoctorUseCase>(),
      listDependents: gi<ListDependentsUseCase>(),
      listConsents: gi<ListConsentsUseCase>(),
      listImplants: gi<ListImplantPassportUseCase>(),
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
    ),
  );

  gi.registerFactory<DependentsCubit>(
    () => DependentsCubit(
      list: gi<ListDependentsUseCase>(),
      listAccessRequests: gi<ListAccessRequestsUseCase>(),
      getUpcomingAppointments: gi<GetUpcomingAppointmentsUseCase>(),
      getAccount: gi<GetAccountUseCase>(),
      add: gi<AddDependentUseCase>(),
      remove: gi<DeleteDependentUseCase>(),
      sendAccessRequest: gi<SendAccessRequestUseCase>(),
      resendAccessRequest: gi<ResendAccessRequestUseCase>(),
      cancelAccessRequest: gi<CancelAccessRequestUseCase>(),
      revokeAccess: gi<RevokeAccessUseCase>(),
    ),
  );

  gi.registerFactory<IncomingRequestCubit>(
    () => IncomingRequestCubit(
      accept: gi<AcceptAccessRequestUseCase>(),
      refuse: gi<RefuseAccessRequestUseCase>(),
    ),
  );

  gi.registerFactory<ConsentsCubit>(
    () => ConsentsCubit(
      list: gi<ListConsentsUseCase>(),
      set: gi<SetConsentUseCase>(),
      listPharmacyOrders: gi<ListPatientPharmacyOrdersUseCase>(),
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
    ),
  );

  gi.registerFactory<ImplantPassportCubit>(
    () => ImplantPassportCubit(
      list: gi<ListImplantPassportUseCase>(),
      export: gi<ExportImplantPassportUseCase>(),
    ),
  );

  gi.registerFactory<ImplantDetailCubit>(
    () => ImplantDetailCubit(export: gi<ExportImplantPassportUseCase>()),
  );

  gi.registerFactory<NotificationPrefsCubit>(
    () => NotificationPrefsCubit(
      get: gi<GetNotificationPreferencesUseCase>(),
      update: gi<UpdateNotificationPreferencesUseCase>(),
      getPro: gi<GetProNotificationPreferencesUseCase>(),
      updatePro: gi<UpdateProNotificationPreferencesUseCase>(),
    ),
  );

  gi.registerFactory<HomeBloc>(
    () => HomeBloc(
      getDashboardSummary: gi<GetDashboardSummaryUseCase>(),
      listTreatmentPlans: gi<ListPatientTreatmentPlansUseCase>(),
      getUpcomingAppointments: gi<GetUpcomingAppointmentsUseCase>(),
      listPrescriptions: gi<ListMyPrescriptionsUseCase>(),
      getDocuments: gi<GetDocumentsUseCase>(),
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
      listDependents: gi<ListDependentsUseCase>(),
    ),
  );

  gi.registerFactory<FinancialBloc>(
    () => FinancialBloc(
      getPendingQuotes: gi<GetPendingQuotesUseCase>(),
      getQuoteById: gi<GetQuoteByIdUseCase>(),
      initiateSignature: gi<InitiateSignatureUseCase>(),
      initiateDeposit: gi<InitiateDepositUseCase>(),
      getDocumentSignedUrl: gi<GetDocumentSignedUrlUseCase>(),
      getQuoteAttachments: gi<GetPatientQuoteAttachmentsUseCase>(),
      getQuoteAttestation: gi<GetPatientQuoteAttestationUseCase>(),
      signQuoteAttestation: gi<SignPatientQuoteAttestationUseCase>(),
      getQuotePaymentSchedule: gi<GetQuotePaymentScheduleUseCase>(),
    ),
  );

  gi.registerFactory<MessagingBloc>(
    () => MessagingBloc(
      getConversations: gi<GetConversationsUseCase>(),
      getMessages: gi<GetConversationMessagesUseCase>(),
      sendMessage: gi<SendMessageUseCase>(),
      markRead: gi<MarkConversationReadUseCase>(),
      getUpcomingAppointments: gi<GetUpcomingAppointmentsUseCase>(),
      getMyPharmacy: gi<GetMyPharmacyUseCase>(),
    ),
  );

  gi.registerFactory<DocumentsBloc>(
    () => DocumentsBloc(
      getDocuments: gi<GetDocumentsUseCase>(),
      getSignedUrl: gi<GetDocumentSignedUrlUseCase>(),
      upload: gi<UploadDocumentUseCase>(),
    ),
  );

  gi.registerFactory<NotificationsBloc>(
    () => NotificationsBloc(repository: gi<NotificationRepository>()),
  );

  gi.registerFactory<ReviewsBloc>(
    () => ReviewsBloc(
      getProviderReviews: gi<GetProviderReviewsUseCase>(),
      submitReview: gi<SubmitReviewUseCase>(),
    ),
  );

  gi.registerFactory<OubliettesBloc>(
    () => OubliettesBloc(
      getDocuments: gi<GetDocumentsUseCase>(),
      getDocumentSignedUrl: gi<GetDocumentSignedUrlUseCase>(),
    ),
  );

  gi.registerFactory<HomeCareRequestCubit>(
    () => HomeCareRequestCubit(gi<ApiClient>()),
  );

  gi.registerFactory<HomeCareListCubit>(
    () => HomeCareListCubit(gi<ApiClient>()),
  );

  gi.registerFactory<HomeCareTrackingCubit>(
    () => HomeCareTrackingCubit(gi<ApiClient>()),
  );
}
