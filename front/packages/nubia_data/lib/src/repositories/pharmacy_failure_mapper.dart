import 'package:dartz/dartz.dart';
import 'package:dio/dio.dart';
import 'package:nubia_data/src/remote/pharmacy_orders/pharmacy_order_dto.dart';
import 'package:nubia_design_system/src/format/plural_format.dart';
import 'package:nubia_domain/src/error/failure.dart';

/// Mapping d'erreurs commun aux repos pharmacie.
///
/// 401 → session expirée ; 404 → introuvable (anti-énumération côté back) ;
/// 409 → transition/action invalide (machine à états serveur), ou
/// `pickup_order_mismatch` (#6349 : token valide mais mauvaise commande,
/// AUCUNE transition côté serveur) ; 410 → token de retrait expiré.
Future<Either<Failure, T>> guardPharmacyCall<T>(
  Future<T> Function() call, {
  required String errorMessage,
}) async {
  try {
    return Right(await call());
  } on DioException catch (e) {
    final status = e.response?.statusCode;
    switch (status) {
      case 401:
        return const Left(UnauthorizedFailure());
      case 404:
        return const Left(NotFoundFailure());
      case 409:
        final data = e.response?.data;
        if (data is Map && data['code'] == 'pickup_order_mismatch') {
          final orderJson = data['order'];
          if (orderJson is Map<String, dynamic>) {
            return Left(
              PickupOrderMismatchFailure(
                PharmacyOrderDto.fromJson(orderJson).toDomain(),
              ),
            );
          }
        }
        // `already_ordered` (#7140) : aucune commande n'a été créée, le
        // message générique « état actuel de la commande » induit en erreur.
        if (data is Map && data['code'] == 'already_ordered') {
          return const Left(
            ServerFailure(
              message: 'Cette ordonnance a déjà été transmise à une pharmacie.',
              statusCode: 409,
              code: 'already_ordered',
            ),
          );
        }
        // `items_not_prepared` (#8586) : la commande est bien `preparing`
        // (transition légale), mais il reste des lignes non cochées « sortie
        // des rayons » — le message générique désignerait à tort le statut.
        if (data is Map && data['code'] == 'items_not_prepared') {
          final prepared = data['prepared'];
          final total = data['total'];
          return Left(
            ServerFailure(
              message: prepared is int && total is int
                  ? '$prepared sur $total ${pluralize(total, 'ligne', 'lignes')} '
                        '${pluralize(total, 'préparée', 'préparées')} — ouvrez '
                        'le détail pour ${pluralize(total, 'la cocher', 'les cocher')}.'
                  : 'Il reste des lignes à sortir des rayons — ouvrez le '
                        'détail pour les cocher.',
              statusCode: 409,
              code: 'items_not_prepared',
            ),
          );
        }
        return const Left(
          ServerFailure(
            message: 'Action impossible dans l’état actuel de la commande.',
            statusCode: 409,
            code: 'invalid_status',
          ),
        );
      case 410:
        return const Left(
          ServerFailure(
            message:
                'Ce code de retrait a expiré. Demandez au patient '
                'd’actualiser son QR code.',
            statusCode: 410,
            code: 'token_expired',
          ),
        );
      // #6900 : cooldown serveur entre deux relances manuelles d'un même
      // devis — message dédié plutôt que le générique `errorMessage`.
      case 429:
        return const Left(
          ServerFailure(
            message:
                'Ce patient a déjà été relancé récemment. '
                'Réessayez dans un instant.',
            statusCode: 429,
            code: 'too_many_requests',
          ),
        );
      default:
        return Left(ServerFailure(message: errorMessage, statusCode: status));
    }
  } catch (_) {
    return const Left(ParseFailure());
  }
}
