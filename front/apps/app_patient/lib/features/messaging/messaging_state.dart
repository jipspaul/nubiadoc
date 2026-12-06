import 'package:equatable/equatable.dart';
import 'package:nubia_domain/nubia_domain.dart';

sealed class MessagingState extends Equatable {
  const MessagingState();

  @override
  List<Object?> get props => [];
}

final class MessagingInitial extends MessagingState {
  const MessagingInitial();
}

final class MessagingConversationsLoading extends MessagingState {
  const MessagingConversationsLoading();
}

final class MessagingConversationsLoaded extends MessagingState {
  final List<Conversation> conversations;

  const MessagingConversationsLoaded(this.conversations);

  @override
  List<Object?> get props => [conversations];
}

final class MessagingConversationsError extends MessagingState {
  final String message;

  const MessagingConversationsError(this.message);

  @override
  List<Object?> get props => [message];
}

final class MessagingThreadLoading extends MessagingState {
  final String conversationId;

  const MessagingThreadLoading(this.conversationId);

  @override
  List<Object?> get props => [conversationId];
}

final class MessagingThreadLoaded extends MessagingState {
  final Conversation conversation;
  final List<Message> messages;
  final bool sending;

  /// Échec ponctuel d'un envoi (#7782) — capté par un `BlocListener`
  /// (SnackBar), ne remplace pas le fil déjà chargé (même règle que #7140).
  final String? sendError;

  /// Numéro affiché par la mention d'urgence sous le composeur (#9004) :
  /// téléphone du cabinet (`cabinet.phone` d'un rendez-vous à venir) pour un
  /// fil cabinet, de la pharmacie déclarée pour un fil pharmacie. `null` si
  /// aucune source n'a pu le résoudre (aucun RDV / pharmacie connue).
  final String? emergencyPhone;

  const MessagingThreadLoaded({
    required this.conversation,
    required this.messages,
    this.sending = false,
    this.sendError,
    this.emergencyPhone,
  });

  /// [sendError] n'a pas de valeur par défaut héritée : tout nouvel appel
  /// efface l'erreur transitoire précédente sauf si explicitement fournie.
  MessagingThreadLoaded copyWith({
    List<Message>? messages,
    bool? sending,
    String? sendError,
  }) =>
      MessagingThreadLoaded(
        conversation: conversation,
        messages: messages ?? this.messages,
        sending: sending ?? this.sending,
        sendError: sendError,
        emergencyPhone: emergencyPhone,
      );

  @override
  List<Object?> get props =>
      [conversation, messages, sending, sendError, emergencyPhone];
}

final class MessagingThreadError extends MessagingState {
  final String conversationId;
  final String message;

  const MessagingThreadError({
    required this.conversationId,
    required this.message,
  });

  @override
  List<Object?> get props => [conversationId, message];
}
