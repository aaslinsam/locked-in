-- Images in Study together chat. Files live in the private "chat-images" bucket at <room code>/<random id>.<ext>.
-- Only room members can upload into their room's folder. An image can be seen only while a message in that room
-- points at it and you are in that room: when the room or the message is deleted, the image can no longer be opened
-- (even if a later room gets the same code).
-- shortcut: files of deleted messages stay in the bucket (unreadable); add a cleanup job if storage use grows.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('chat-images', 'chat-images', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

alter table public.messages add column if not exists image_path text;
alter table public.messages drop constraint if exists messages_body_check;
alter table public.messages add constraint messages_body_check
  check (char_length(body) <= 500 and (char_length(body) >= 1 or image_path is not null));

-- yes/no only: may the signed-in person see this stored image?
create or replace function public.chat_image_visible(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from messages m where m.image_path = p_name and is_room_member(m.room_code))
$$;

drop policy if exists "members write chat" on public.messages;
create policy "members write chat" on public.messages for insert to authenticated
  with check (user_id = auth.uid() and public.is_room_member(room_code)
              and (reply_to is null or public.reply_in_room(reply_to, room_code))
              and (image_path is null or image_path ~ ('^' || room_code || '/[0-9a-f-]{36}\.(jpg|png|webp|gif)$')));

drop policy if exists "room members upload chat images" on storage.objects;
create policy "room members upload chat images" on storage.objects for insert to authenticated
  with check (bucket_id = 'chat-images' and public.is_room_member((storage.foldername(name))[1]));

drop policy if exists "room members read chat images" on storage.objects;
create policy "room members read chat images" on storage.objects for select to authenticated
  using (bucket_id = 'chat-images' and public.chat_image_visible(name));

do $$
begin
  revoke all on function public.chat_image_visible(text) from public, anon;
  grant execute on function public.chat_image_visible(text) to authenticated;
end $$;
