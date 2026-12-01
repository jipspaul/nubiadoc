import 'package:equatable/equatable.dart';
import 'package:nubia_domain/nubia_domain.dart';

abstract class AppointmentsEvent extends Equatable {
  const AppointmentsEvent();

  @override
  List<Object?> get props => [];
}

class AppointmentsSearchChanged extends AppointmentsEvent {
  final String query;
  // #6431 : filtres structurés de `SearchProvidersQuery`
  // (api/src/marketplace.rs) portés par les puces « Téléconsult »/« Secteur
  // 1 » — aucun terme en langue naturelle ajouté à [query] ne peut les
  // représenter fiablement (ex. « téléconsultation » ne matche ni le nom ni
  // la spécialité d'un praticien).
  final bool? teleconsult;
  final String? sector;
  // #6449 : même raisonnement pour « Disponible »/« Généraliste » — [specialty]
  // (uuid) et [available] (`today`/`this_week`/jour de semaine) sont les
  // filtres structurés correspondants, aucun terme en langue naturelle ajouté
  // à [query] ne peut les représenter fiablement (« disponible »/« généraliste »
  // ne matchent ni le nom ni la spécialité d'un praticien).
  final String? specialty;
  final String? available;
  // #8276 : filtres géographiques extraits par `/v1/search/parse`
  // (ex. « à 75002 », « près de Bastille ») — purement issus de
  // l'interprétation langage naturel, aucune puce équivalente.
  final String? place;
  final String? near;
  // #8788 : filtres structurés extraits par `/v1/search/parse` (« pmr »,
  // « nouveaux patients »…) — mêmes raisons que [teleconsult]/[sector] :
  // aucun terme en langue naturelle ne peut les représenter fiablement dans
  // [query] (aucun praticien ne s'appelle « pmr »).
  final bool? pmr;
  final bool? acceptsNewPatients;
  const AppointmentsSearchChanged(
    this.query, {
    this.teleconsult,
    this.sector,
    this.specialty,
    this.available,
    this.place,
    this.near,
    this.pmr,
    this.acceptsNewPatients,
  });

  @override
  List<Object?> get props => [
        query,
        teleconsult,
        sector,
        specialty,
        available,
        place,
        near,
        pmr,
        acceptsNewPatients,
      ];
}

class AppointmentsProviderSelected extends AppointmentsEvent {
  final ProviderResult provider;
  // #5357 : posé quand la sélection vient d'un clic sur une puce créneau de
  // la carte résultat (bloc `.slots`) — une fois l'agenda complet chargé, ce
  // créneau est automatiquement sélectionné (et son hold posé si
  // authentifié) pour enchaîner directement sur la réservation.
  final String? preselectSlotId;
  const AppointmentsProviderSelected(this.provider, {this.preselectSlotId});

  @override
  List<Object?> get props => [provider, preselectSlotId];
}

/// #6459 : hand-off tunnel SSR → app — le lien de créneau du SSR
/// (`api/src/web_tunnel/`) ne porte que `providerId`/`slotId` en query
/// string, jamais un `ProviderResult` déjà résolu (au contraire de
/// [AppointmentsProviderSelected], posé depuis un praticien déjà chargé en
/// mémoire). Le praticien doit d'abord être récupéré (GET /v1/providers/:id)
/// avant de pouvoir enchaîner sur le chargement des créneaux.
class AppointmentsDeepLinkRequested extends AppointmentsEvent {
  final String providerId;
  final String? slotId;
  const AppointmentsDeepLinkRequested({required this.providerId, this.slotId});

  @override
  List<Object?> get props => [providerId, slotId];
}

class AppointmentsSlotSelected extends AppointmentsEvent {
  final Slot slot;
  const AppointmentsSlotSelected(this.slot);

  @override
  List<Object?> get props => [slot];
}

class AppointmentsMotifChanged extends AppointmentsEvent {
  final String motif;
  const AppointmentsMotifChanged(this.motif);

  @override
  List<Object?> get props => [motif];
}

/// #5362 : un visiteur anonyme confirme son RDV et crée son compte dans le
/// même formulaire — les champs "Vos informations" ne sont renseignés (et
/// pris en compte) que lorsque [createAccount] vaut `true` (l'utilisateur
/// n'a pas encore de session).
class AppointmentsBookingConfirmed extends AppointmentsEvent {
  const AppointmentsBookingConfirmed({
    this.firstName = '',
    this.lastName = '',
    this.dateOfBirth,
    this.phone = '',
    this.email = '',
    this.precisions = '',
    this.createAccount = false,
    this.remindersEnabled = true,
    this.cguAccepted = false,
    this.onBehalfOf,
  });

  final String firstName;
  final String lastName;
  final DateTime? dateOfBirth;
  final String phone;
  final String email;
  final String precisions;
  final bool createAccount;
  final bool remindersEnabled;
  final bool cguAccepted;
  // #5659 : `id` du dépendant pour lequel réserver (compte tuteur connecté),
  // `null` pour réserver pour le compte connecté lui-même.
  final String? onBehalfOf;

  @override
  List<Object?> get props => [
        firstName,
        lastName,
        dateOfBirth,
        phone,
        email,
        precisions,
        createAccount,
        remindersEnabled,
        cguAccepted,
        onBehalfOf,
      ];
}

/// Le verrou de 10 min (#5363) est arrivé à expiration côté client (décompte
/// du récapitulatif à zéro) : le créneau redevient sélectionnable, l'ancien
/// hold_token n'est plus valide côté API.
class AppointmentsHoldExpired extends AppointmentsEvent {
  const AppointmentsHoldExpired();
}

/// Retour à la liste des praticiens depuis les créneaux (bouton retour
/// système/AppBar, geste swipe-back).
class AppointmentsBackToSearch extends AppointmentsEvent {
  const AppointmentsBackToSearch();
}
