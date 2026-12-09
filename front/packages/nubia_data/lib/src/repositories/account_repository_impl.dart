import 'package:dartz/dartz.dart';
import 'package:dio/dio.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_data/src/remote/account/account_api.dart';
import 'package:nubia_domain/src/entities/consent.dart';
import 'package:nubia_domain/src/entities/medical_questionnaire.dart';
import 'package:nubia_domain/src/entities/patient_account.dart';
import 'package:nubia_domain/src/entities/questionnaire_template.dart';
import 'package:nubia_domain/src/entities/referring_doctor.dart';
import 'package:nubia_domain/src/repositories/account_repository.dart';

class AccountRepositoryImpl implements AccountRepository {
  final AccountApi _api;

  const AccountRepositoryImpl(this._api);

  @override
  Future<Either<Failure, PatientAccount>> getAccount() async {
    try {
      final dto = await _api.getAccount();
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, PatientAccount>> updateAccount({
    String? firstName,
    String? lastName,
    String? phone,
    DateTime? dateOfBirth,
  }) async {
    try {
      final body = <String, dynamic>{};
      if (firstName != null) body['first_name'] = firstName;
      if (lastName != null) body['last_name'] = lastName;
      if (phone != null) body['phone'] = phone;
      // The API only accepts birth_date while it is still unset (first-time
      // onboarding fill) — it rejects it with a 422 once the account already
      // has one (cf. api/src/auth/mod.rs patch_account).
      if (dateOfBirth != null) {
        body['birth_date'] = dateOfBirth.toIso8601String().substring(0, 10);
      }
      final dto = await _api.updateAccount(body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, HealthCoverage>> getCoverage() async {
    try {
      final dto = await _api.getCoverage();
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, HealthCoverage>> updateCoverage({
    required HealthInsuranceRegime regime,
    String? amc,
    String? numeroAdherent,
    bool thirdPartyPayment = false,
  }) async {
    try {
      final body = <String, dynamic>{
        'regime_obligatoire': _regimeToString(regime),
        'tiers_payant': thirdPartyPayment,
      };
      if (amc != null || numeroAdherent != null) {
        // L'API exige actuellement amc + numero_adherent comme champs requis
        // (non optionnels) : on envoie toujours les deux clés dès que l'une
        // est renseignée, sinon un 422 "missing field" bloque la sauvegarde
        // silencieusement (cf. issue #3434).
        body['mutuelle'] = {
          'amc': amc ?? '',
          'numero_adherent': numeroAdherent ?? '',
        };
      }
      final dto = await _api.updateCoverage(body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, List<Dependent>>> getDependents() async {
    try {
      final dtos = await _api.getDependents();
      return Right(dtos.map((d) => d.toDomain()).toList());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, Dependent>> addDependent({
    required String firstName,
    required String lastName,
    DateTime? birthDate,
    required DependentRelationship relationship,
  }) async {
    try {
      final body = <String, dynamic>{
        'first_name': firstName,
        'last_name': lastName,
        'relationship': _relationshipToString(relationship),
        if (birthDate != null)
          'birth_date': birthDate.toIso8601String().substring(0, 10),
      };
      final dto = await _api.addDependent(body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, Dependent>> updateDependent(
    String id, {
    String? firstName,
    String? lastName,
    DateTime? birthDate,
    DependentRelationship? relationship,
  }) async {
    try {
      final body = <String, dynamic>{
        if (firstName != null) 'first_name': firstName,
        if (lastName != null) 'last_name': lastName,
        if (birthDate != null)
          'birth_date': birthDate.toIso8601String().substring(0, 10),
        if (relationship != null)
          'relationship': _relationshipToString(relationship),
      };
      final dto = await _api.updateDependent(id, body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      final apiCode = e.response?.data is Map
          ? (e.response!.data as Map)['code'] as String?
          : null;
      if (e.response?.statusCode == 422 && apiCode == 'adult_requires_consent') {
        return const Left(ValidationFailure(
          message: "Ce proche est désormais majeur : vous ne pouvez plus "
              'modifier ses informations sans son accord. Invitez-le comme '
              'proche adulte pour obtenir un accès.',
        ));
      }
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, void>> deleteDependent(String id) async {
    try {
      await _api.deleteDependent(id);
      return const Right(null);
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, List<AccessRequest>>> getAccessRequests() async {
    try {
      final dtos = await _api.getAccessRequests();
      return Right(dtos.map((d) => d.toDomain()).toList());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, AccessRequest>> sendAccessRequest({
    required String firstName,
    required String lastName,
    required DependentRelationship relationship,
    required AccessRequestChannel channel,
    required Set<AccessRight> scope,
    String? email,
    String? phone,
  }) async {
    try {
      final body = <String, dynamic>{
        'first_name': firstName,
        'last_name': lastName,
        'relationship': _relationshipToString(relationship),
        'channel': _channelToString(channel),
        'scope': scope.map(_rightToString).toList(),
        if (email != null) 'email': email,
        if (phone != null) 'phone': phone,
      };
      final dto = await _api.sendAccessRequest(body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, AccessRequest>> resendAccessRequest(String id) async {
    try {
      final dto = await _api.resendAccessRequest(id);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, void>> cancelAccessRequest(String id) async {
    try {
      await _api.cancelAccessRequest(id);
      return const Right(null);
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, AccessRequest>> acceptAccessRequest(
    String id, {
    Set<AccessRight>? scope,
  }) async {
    try {
      final dto = await _api.acceptAccessRequest(
        id,
        body: scope == null
            ? null
            : {'scope': scope.map(_rightToString).toList()},
      );
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, AccessRequest>> refuseAccessRequest(String id) async {
    try {
      final dto = await _api.refuseAccessRequest(id);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, void>> revokeAccess(String id) async {
    try {
      await _api.revokeAccess(id);
      return const Right(null);
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, String>> uploadCoverageCard({
    required String filePath,
    required String mimeType,
    required CoverageCardSide side,
  }) async {
    try {
      final sideString = side == CoverageCardSide.recto ? 'recto' : 'verso';
      final documentId = await _api.uploadCoverageCard(
        filePath: filePath,
        mimeType: mimeType,
        side: sideString,
      );
      return Right(documentId);
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, List<Consent>>> getConsents() async {
    try {
      final dtos = await _api.getConsents();
      return Right(dtos.map((d) => d.toDomain()).toList());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, ReferringDoctor?>> getReferringDoctor() async {
    try {
      final dto = await _api.getReferringDoctor();
      return Right(dto?.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, ReferringDoctor>> setReferringDoctor({
    String? providerId,
    required String name,
    String? specialty,
    String? phone,
    String? email,
    String? address,
  }) async {
    try {
      // `PUT /v1/account/referring-doctor` applique `deny_unknown_fields`
      // (`api/src/auth/mod.rs` `PutReferringDoctorBody`) : seuls `provider_id`
      // seul, ou `free_name`/`free_phone`/`free_address`, sont acceptés.
      // `specialty`/`email` n'ont pas d'équivalent côté API (specialty est
      // résolue par le backend depuis le provider ; il n'existe pas de
      // `free_email`) — les envoyer, comme `name`/`phone`/`address` non
      // préfixés, fait tomber la requête en 422 par `deny_unknown_fields`.
      final body = providerId != null
          ? <String, dynamic>{'provider_id': providerId}
          : <String, dynamic>{
              'free_name': name,
              if (phone != null) 'free_phone': phone,
              if (address != null) 'free_address': address,
            };
      final dto = await _api.setReferringDoctor(body);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, MedicalQuestionnaire?>> getMedicalQuestionnaire({
    required String cabinetId,
  }) async {
    try {
      final dto = await _api.getMedicalQuestionnaire(cabinetId);
      return Right(dto?.toDomain());
    } on DioException catch (e) {
      return Left(_mapMedicalQuestionnaireError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, MedicalQuestionnaire>> createMedicalQuestionnaire({
    required String cabinetId,
    required Map<String, dynamic> payload,
  }) async {
    try {
      final dto = await _api.createMedicalQuestionnaire({
        'cabinet_id': cabinetId,
        'payload': payload,
      });
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapMedicalQuestionnaireError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, MedicalQuestionnaire>> patchMedicalQuestionnaire({
    required String cabinetId,
    Map<String, dynamic>? payload,
    bool submit = false,
  }) async {
    try {
      final dto = await _api.patchMedicalQuestionnaire({
        'cabinet_id': cabinetId,
        if (payload != null) 'payload': payload,
        'submit': submit,
      });
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapMedicalQuestionnaireError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, QuestionnaireTemplate>>
      getActiveMedicalQuestionnaireTemplate({
    required String cabinetId,
  }) async {
    try {
      final dto = await _api.getActiveMedicalQuestionnaireTemplate(cabinetId);
      return Right(dto.toDomain());
    } on DioException catch (e) {
      return Left(_mapMedicalQuestionnaireError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  /// `409`/`404` sont des signaux de contrôle attendus (brouillon
  /// existant/absent, cf. `MedicalQuestionnaireCubit`) — distincts d'une
  /// vraie erreur serveur, contrairement à `_mapError`.
  Failure _mapMedicalQuestionnaireError(DioException e) {
    final statusCode = e.response?.statusCode;
    if (statusCode == 401) return const UnauthorizedFailure();
    if (statusCode == 404) return const NotFoundFailure();
    if (statusCode == 409) {
      return const ServerFailure(
        message: 'Un brouillon existe déjà.',
        statusCode: 409,
      );
    }
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout) {
      return const NetworkFailure();
    }
    return ServerFailure(
      message: 'Erreur serveur lors de l\'enregistrement du questionnaire.',
      statusCode: statusCode,
    );
  }

  Failure _mapError(DioException e) {
    final statusCode = e.response?.statusCode;
    if (statusCode == 401) return const UnauthorizedFailure();
    if (statusCode == 422) {
      return const ValidationFailure(
        message: 'Numéro de téléphone invalide.',
      );
    }
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout) {
      return const NetworkFailure();
    }
    return ServerFailure(
      message: 'Erreur serveur lors de la mise à jour du compte.',
      statusCode: statusCode,
    );
  }

  static String _regimeToString(HealthInsuranceRegime regime) {
    switch (regime) {
      case HealthInsuranceRegime.ame:
        return 'ame';
      case HealthInsuranceRegime.css:
        return 'css';
      case HealthInsuranceRegime.regimeGeneral:
        return 'regime_general';
    }
  }

  static String _relationshipToString(DependentRelationship rel) {
    switch (rel) {
      case DependentRelationship.enfant:
        return 'enfant';
      case DependentRelationship.conjoint:
        return 'conjoint';
      case DependentRelationship.autre:
        return 'autre';
    }
  }

  static String _channelToString(AccessRequestChannel channel) {
    switch (channel) {
      case AccessRequestChannel.email:
        return 'email';
      case AccessRequestChannel.sms:
        return 'sms';
    }
  }

  static String _rightToString(AccessRight right) {
    switch (right) {
      case AccessRight.rendezVous:
        return 'rendez_vous';
      case AccessRight.documents:
        return 'documents';
      case AccessRight.ordonnances:
        return 'ordonnances';
      case AccessRight.dossierMedical:
        return 'dossier_medical';
      case AccessRight.messages:
        return 'messages';
    }
  }

  @override
  Future<Either<Failure, void>> setConsent({
    required String purpose,
    required bool granted,
  }) async {
    try {
      await _api.putConsent(purpose: purpose, granted: granted);
      return const Right(null);
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, AvatarImage?>> getAvatar() async {
    try {
      final result = await _api.getAvatar();
      if (result == null) return const Right(null);
      return Right(AvatarImage(bytes: result.$1, mimeType: result.$2));
    } on DioException catch (e) {
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }

  @override
  Future<Either<Failure, void>> setAvatar({
    required List<int> bytes,
    required String mimeType,
  }) async {
    try {
      await _api.putAvatar(bytes: bytes, mimeType: mimeType);
      return const Right(null);
    } on DioException catch (e) {
      if (e.response?.statusCode == 422) {
        return const Left(ValidationFailure(
            message: 'Image invalide (JPEG/PNG/WebP, 300 Ko max).'));
      }
      return Left(_mapError(e));
    } catch (e) {
      return const Left(ParseFailure());
    }
  }
}
