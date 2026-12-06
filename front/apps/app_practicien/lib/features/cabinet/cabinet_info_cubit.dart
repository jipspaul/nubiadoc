import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

sealed class CabinetInfoState extends Equatable {
  const CabinetInfoState();

  @override
  List<Object?> get props => [];
}

final class CabinetInfoIdle extends CabinetInfoState {
  const CabinetInfoIdle();
}

final class CabinetInfoLoading extends CabinetInfoState {
  const CabinetInfoLoading();
}

/// Cabinet déjà créé chargé depuis `GET /v1/cabinet` (#8974) — permet à
/// l'écran de pré-remplir les champs plutôt que de partir d'un formulaire
/// vide qui écraserait nom/adresse/téléphone au moment du PATCH.
final class CabinetInfoLoaded extends CabinetInfoState {
  final CabinetInfo info;
  const CabinetInfoLoaded(this.info);

  @override
  List<Object?> get props => [info];
}

final class CabinetInfoSuccess extends CabinetInfoState {
  const CabinetInfoSuccess();
}

final class CabinetInfoFailure extends CabinetInfoState {
  final String message;
  const CabinetInfoFailure(this.message);

  @override
  List<Object?> get props => [message];
}

class CabinetInfoCubit extends Cubit<CabinetInfoState>
    with SafeEmitMixin<CabinetInfoState> {
  CabinetInfoCubit({
    required GetCabinetUseCase getCabinet,
    required UpdateCabinetUseCase updateCabinet,
  })  : _getCabinet = getCabinet,
        _updateCabinet = updateCabinet,
        super(const CabinetInfoIdle());

  final GetCabinetUseCase _getCabinet;
  final UpdateCabinetUseCase _updateCabinet;

  /// Charge le cabinet existant (#8974) pour pré-remplir le formulaire —
  /// sans ça, l'écran d'édition s'ouvre vide même sur un cabinet déjà
  /// renseigné.
  Future<void> load() async {
    emit(const CabinetInfoLoading());
    final result = await _getCabinet();
    result.fold(
      (failure) => safeEmit(CabinetInfoFailure(failure.message)),
      (info) => safeEmit(CabinetInfoLoaded(info)),
    );
  }

  Future<void> submit({
    required String name,
    required String address,
    required String phone,
    String? siret,
  }) async {
    emit(const CabinetInfoLoading());
    final result = await _updateCabinet(
      UpdateCabinetRequest(
        name: name,
        address: address,
        phone: phone,
        siret: siret?.isEmpty == true ? null : siret,
      ),
    );
    result.fold(
      (failure) => safeEmit(CabinetInfoFailure(failure.message)),
      (_) => safeEmit(const CabinetInfoSuccess()),
    );
  }
}
